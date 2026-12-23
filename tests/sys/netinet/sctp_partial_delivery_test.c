/*-
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * A message that is longer than the partial delivery point is handed to the
 * reader in pieces, while its other fragments still arrive.
 *
 * In the first two tests several readers take such messages as fast as they
 * can, so that a reader often takes the end of a message at the moment SCTP
 * input adds it.  In the other two the association is aborted while a reader
 * waits for the rest of a message.
 */

#include <sys/param.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/uio.h>

#include <netinet/in.h>
#include <netinet/sctp.h>

#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <atf-c.h>

#define	PAIRS		4
#define	SECONDS		10
#define	STALL_SECONDS	10
#define	DELIVERY_POINT	4096
#define	MESSAGE_SIZE	65536
#define	MESSAGE_WORDS	(MESSAGE_SIZE / sizeof(uint32_t))
#define	MAX_MESSAGES	(1024 * 1024)
#define	PART_SIZE	16384

struct pair {
	pthread_t reader;
	pthread_t sender;
	int in;
	int out;
	bool unordered;
	uint32_t next;			/* number of the next message */
	uint8_t *seen;			/* by number */
	uint32_t sent;
	uint32_t received;
	uint32_t in_pieces;		/* messages that came in pieces */
	uint32_t aborted;		/* associations */
	/* Of the present association. */
	uint32_t now_sent;
	uint32_t now_received;
	bool was_aborted;
	atomic_bool reader_done;
	char reader_error[128];		/* empty: none */
	char sender_error[128];
};

static atomic_bool stop;

/* Only the main thread may use the ATF macros. */
static void *thread_error(char *, size_t, const char *, ...)
    __printflike(3, 4);

static void *
thread_error(char *error, size_t len, const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	vsnprintf(error, len, fmt, ap);
	va_end(ap);
	return (NULL);
}

/* The first word is the number of the message, the others follow from it. */
static uint32_t
message_word(uint32_t number, size_t i)
{
	return (i == 0 ? number : number * 2654435761U + (uint32_t)i);
}

static void *
sender(void *arg)
{
	struct pair *p = arg;
	struct sctp_sndinfo info;
	struct iovec iov;
	uint32_t *data, number;
	ssize_t n;
	size_t i;

	data = malloc(MESSAGE_SIZE);
	if (data == NULL)
		return (thread_error(p->sender_error, sizeof(p->sender_error),
		    "malloc: %s", strerror(errno)));
	memset(&info, 0, sizeof(info));
	if (p->unordered)
		info.snd_flags = SCTP_UNORDERED;
	while (!atomic_load(&stop) && p->next < MAX_MESSAGES) {
		number = p->next++;
		for (i = 0; i < MESSAGE_WORDS; i++)
			data[i] = message_word(number, i);
		iov.iov_base = data;
		iov.iov_len = MESSAGE_SIZE;
		n = sctp_sendv(p->out, &iov, 1, NULL, 0, &info, sizeof(info),
		    SCTP_SENDV_SNDINFO, 0);
		if (n != MESSAGE_SIZE) {
			thread_error(p->sender_error, sizeof(p->sender_error),
			    "message %u: sctp_sendv: %zd, %s", number, n,
			    n < 0 ? strerror(errno) : "short");
			break;
		}
		p->now_sent++;
	}
	free(data);
	/* The reader gets what is on the way, and then the end. */
	if (shutdown(p->out, SHUT_WR) != 0 && p->sender_error[0] == '\0')
		thread_error(p->sender_error, sizeof(p->sender_error),
		    "shutdown: %s", strerror(errno));
	return (NULL);
}

static void
read_messages(struct pair *p, uint32_t *data)
{
	struct pollfd pfd;
	struct sctp_rcvinfo info;
	struct iovec iov;
	socklen_t infolen;
	uint32_t tsn;
	ssize_t n;
	size_t have, i;
	unsigned int infotype;
	int flags, pieces;
	bool cut;

#define	FAIL(...) do {							\
	thread_error(p->reader_error, sizeof(p->reader_error),		\
	    __VA_ARGS__);						\
	return;								\
} while (0)

	have = 0;
	tsn = 0;
	pieces = 0;
	cut = false;
	for (;;) {
		iov.iov_base = (char *)data + have;
		iov.iov_len = MESSAGE_SIZE + 1 - have;
		infolen = sizeof(info);
		infotype = SCTP_RECVV_NOINFO;
		flags = MSG_DONTWAIT;
		n = sctp_recvv(p->in, &iov, 1, NULL, NULL, &info, &infolen,
		    &infotype, &flags);
		if (n < 0 && errno == EAGAIN) {
			pfd.fd = p->in;
			pfd.events = POLLIN;
			if (poll(&pfd, 1, STALL_SECONDS * 1000) == 0)
				FAIL("message %u: nothing arrived for %d s "
				    "after %zu bytes", p->now_received,
				    STALL_SECONDS, have);
			continue;
		}
		if (n < 0 && errno == ECONNABORTED && p->unordered) {
			p->was_aborted = true;
			return;
		}
		if (n < 0)
			FAIL("message %u: sctp_recvv: %s", p->now_received,
			    strerror(errno));
		if (n == 0)
			break;
		if (infotype != SCTP_RECVV_RCVINFO)
			FAIL("message %u: no receive information",
			    p->now_received);
		/*
		 * A message is known by the TSN of its first fragment.  If the
		 * association is aborted, a message may lack its end, and
		 * those that were complete by then follow.
		 */
		if (have != 0 && info.rcv_tsn != tsn) {
			memmove(data, iov.iov_base, n);
			have = 0;
			pieces = 0;
			cut = true;
		}
		tsn = info.rcv_tsn;
		have += (size_t)n;
		pieces++;
		if (have > MESSAGE_SIZE)
			FAIL("message %u is too long", p->now_received);
		if ((flags & MSG_EOR) == 0)
			continue;
		if (have != MESSAGE_SIZE) {
			have = 0;
			pieces = 0;
			cut = true;
			continue;
		}
		if (data[0] >= MAX_MESSAGES || p->seen[data[0]] != 0 ||
		    (!p->unordered && data[0] != p->now_received))
			FAIL("message %u has the number %u", p->now_received,
			    data[0]);
		for (i = 1; i < MESSAGE_WORDS; i++)
			if (data[i] != message_word(data[0], i))
				FAIL("message %u: wrong data at %zu",
				    p->now_received, i * sizeof(data[0]));
		p->seen[data[0]] = 1;
		p->now_received++;
		if (pieces > 1)
			p->in_pieces++;
		have = 0;
		pieces = 0;
	}
	if (have != 0 || cut)
		FAIL("a message was cut short after %u whole ones",
		    p->now_received);
#undef FAIL
}

static void *
reader(void *arg)
{
	struct pair *p = arg;
	uint32_t *data;

	/* With room for one more byte, to notice a message that is too long. */
	data = malloc(MESSAGE_SIZE + 1);
	if (data == NULL)
		thread_error(p->reader_error, sizeof(p->reader_error),
		    "malloc: %s", strerror(errno));
	else
		read_messages(p, data);
	free(data);
	atomic_store(&p->reader_done, true);
	return (NULL);
}

static void
require_sctp(void)
{
	int s;

	s = socket(AF_INET, SOCK_STREAM, IPPROTO_SCTP);
	if (s < 0 && errno == EPROTONOSUPPORT)
		atf_tc_skip("SCTP is not loaded");
	ATF_REQUIRE_MSG(s >= 0, "socket: %s", strerror(errno));
	close(s);
	if (sysconf(_SC_NPROCESSORS_ONLN) < 2)
		atf_tc_skip("needs two CPUs");
}

static int
sctp_socket(void)
{
	int s;

	s = socket(AF_INET, SOCK_STREAM, IPPROTO_SCTP);
	ATF_REQUIRE_MSG(s >= 0, "socket: %s", strerror(errno));
	return (s);
}

static void
associate(int *client, int *server)
{
	const struct timeval tv = { .tv_sec = STALL_SECONDS };
	const uint32_t point = DELIVERY_POINT;
	const int on = 1;
	struct sockaddr_in sin;
	socklen_t len;
	int listener;

	memset(&sin, 0, sizeof(sin));
	sin.sin_len = sizeof(sin);
	sin.sin_family = AF_INET;
	sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	listener = sctp_socket();
	ATF_REQUIRE_MSG(bind(listener, (struct sockaddr *)&sin,
	    sizeof(sin)) == 0, "bind: %s", strerror(errno));
	len = sizeof(sin);
	ATF_REQUIRE(getsockname(listener, (struct sockaddr *)&sin, &len) == 0);
	ATF_REQUIRE(listen(listener, 1) == 0);
	*client = sctp_socket();
	ATF_REQUIRE_MSG(connect(*client, (struct sockaddr *)&sin,
	    sizeof(sin)) == 0, "connect: %s", strerror(errno));
	*server = accept(listener, NULL, NULL);
	ATF_REQUIRE_MSG(*server >= 0, "accept: %s", strerror(errno));
	close(listener);
	ATF_REQUIRE(setsockopt(*client, SOL_SOCKET, SO_SNDTIMEO, &tv,
	    sizeof(tv)) == 0);
	ATF_REQUIRE(setsockopt(*server, SOL_SOCKET, SO_RCVTIMEO, &tv,
	    sizeof(tv)) == 0);
	ATF_REQUIRE_MSG(setsockopt(*server, IPPROTO_SCTP,
	    SCTP_PARTIAL_DELIVERY_POINT, &point, sizeof(point)) == 0,
	    "SCTP_PARTIAL_DELIVERY_POINT: %s", strerror(errno));
	ATF_REQUIRE_MSG(setsockopt(*server, IPPROTO_SCTP, SCTP_RECVRCVINFO,
	    &on, sizeof(on)) == 0, "SCTP_RECVRCVINFO: %s", strerror(errno));
}

/* A new association carries a message. */
static void
check_sctp(void)
{
	int client, server;
	char c;

	associate(&client, &server);
	ATF_REQUIRE_MSG(send(client, "x", 1, 0) == 1, "send: %s",
	    strerror(errno));
	c = 0;
	ATF_REQUIRE_MSG(recv(server, &c, 1, 0) == 1, "recv: %s",
	    strerror(errno));
	ATF_REQUIRE_EQ('x', c);
	close(client);
	close(server);
}

static void
start_pair(struct pair *p)
{
	associate(&p->out, &p->in);
	p->now_sent = p->now_received = 0;
	p->was_aborted = false;
	atomic_store(&p->reader_done, false);
	ATF_REQUIRE_EQ(0, pthread_create(&p->reader, NULL, reader, p));
	ATF_REQUIRE_EQ(0, pthread_create(&p->sender, NULL, sender, p));
}

/*
 * Wait for both threads.  Returns false if something went wrong.
 *
 * The fragments of unordered messages have only their TSNs, so SCTP cannot go
 * back when the delivery of a message has begun and the first fragment of an
 * earlier one arrives late: it aborts the association.  That is a known limit
 * and not a failure here.
 */
static bool
finish_pair(struct pair *p)
{
	bool ok;

	ATF_REQUIRE_EQ(0, pthread_join(p->reader, NULL));
	ATF_REQUIRE_EQ(0, pthread_join(p->sender, NULL));
	close(p->in);
	close(p->out);
	p->sent += p->now_sent;
	p->received += p->now_received;
	if (p->was_aborted) {
		p->aborted++;
		p->sender_error[0] = '\0';
		return (true);
	}
	ok = p->reader_error[0] == '\0' && p->sender_error[0] == '\0' &&
	    p->now_sent == p->now_received;
	if (!ok)
		atf_tc_fail_nonfatal("%u messages sent, %u received; "
		    "reader: %s; sender: %s", p->now_sent, p->now_received,
		    p->reader_error, p->sender_error);
	return (ok);
}

static void
partial_delivery(bool unordered)
{
	struct pair pairs[PAIRS], *p;
	struct timespec end, now;
	uint32_t in_pieces;
	int i;
	bool running[PAIRS];

	require_sctp();
	memset(pairs, 0, sizeof(pairs));
	for (i = 0; i < PAIRS; i++) {
		p = &pairs[i];
		p->unordered = unordered;
		p->seen = calloc(MAX_MESSAGES, sizeof(p->seen[0]));
		ATF_REQUIRE(p->seen != NULL);
	}
	for (i = 0; i < PAIRS; i++) {
		start_pair(&pairs[i]);
		running[i] = true;
	}
	clock_gettime(CLOCK_MONOTONIC, &end);
	end.tv_sec += SECONDS;
	do {
		usleep(10 * 1000);
		for (i = 0; i < PAIRS; i++) {
			p = &pairs[i];
			if (!running[i] || !atomic_load(&p->reader_done))
				continue;
			running[i] = finish_pair(p);
			if (running[i])
				start_pair(p);
		}
		clock_gettime(CLOCK_MONOTONIC, &now);
	} while (timespeccmp(&now, &end, <));
	atomic_store(&stop, true);

	in_pieces = 0;
	for (i = 0; i < PAIRS; i++) {
		p = &pairs[i];
		if (running[i])
			(void)finish_pair(p);
		printf("pair %d: %u messages sent, %u received, %u in pieces, "
		    "%u associations aborted\n", i, p->sent, p->received,
		    p->in_pieces, p->aborted);
		ATF_CHECK(p->received > 0);
		in_pieces += p->in_pieces;
		free(p->seen);
	}
	ATF_CHECK_MSG(in_pieces > 0, "no message came in pieces");
	check_sctp();
}

struct waiting_reader {
	int s;
	size_t len;
	int error;
	bool wrong;
};

static char
part_byte(size_t i)
{
	return ((char)(i * 7 + i / 251));
}

/* Read until the end or an error, blocking for the rest of the message. */
static void *
waiting_reader(void *arg)
{
	static char data[MESSAGE_SIZE];
	struct waiting_reader *r = arg;
	ssize_t i, n;

	while ((n = recv(r->s, data, sizeof(data), 0)) > 0) {
		for (i = 0; i < n; i++)
			if (data[i] != part_byte(r->len + i))
				r->wrong = true;
		r->len += n;
	}
	r->error = n < 0 ? errno : 0;
	return (NULL);
}

static void
partial_delivery_abort(bool unordered)
{
	static char data[PART_SIZE];
	const struct linger linger = { .l_onoff = 1, .l_linger = 0 };
	const uint32_t level = 0;
	const int on = 1;
	struct waiting_reader r;
	struct sctp_sndinfo info;
	struct iovec iov;
	pthread_t thread;
	ssize_t n;
	size_t i;
	int client;

	require_sctp();
	memset(&r, 0, sizeof(r));
	associate(&client, &r.s);
	ATF_REQUIRE_MSG(setsockopt(client, IPPROTO_SCTP, SCTP_EXPLICIT_EOR,
	    &on, sizeof(on)) == 0, "SCTP_EXPLICIT_EOR: %s", strerror(errno));
	ATF_REQUIRE_MSG(setsockopt(client, IPPROTO_SCTP, SCTP_NODELAY, &on,
	    sizeof(on)) == 0, "SCTP_NODELAY: %s", strerror(errno));
	/* Without interleaving, recv(2) waits for the rest of a message. */
	ATF_REQUIRE_MSG(setsockopt(r.s, IPPROTO_SCTP, SCTP_FRAGMENT_INTERLEAVE,
	    &level, sizeof(level)) == 0, "SCTP_FRAGMENT_INTERLEAVE: %s",
	    strerror(errno));
	ATF_REQUIRE_EQ(0, pthread_create(&thread, NULL, waiting_reader, &r));

	for (i = 0; i < sizeof(data); i++)
		data[i] = part_byte(i);
	memset(&info, 0, sizeof(info));
	if (unordered)
		info.snd_flags = SCTP_UNORDERED;
	iov.iov_base = data;
	iov.iov_len = sizeof(data);
	n = sctp_sendv(client, &iov, 1, NULL, 0, &info, sizeof(info),
	    SCTP_SENDV_SNDINFO, 0);
	ATF_REQUIRE_MSG(n == (ssize_t)sizeof(data), "sctp_sendv: %zd, %s", n,
	    strerror(errno));
	/* The reader takes what there is, and waits. */
	usleep(300 * 1000);

	ATF_REQUIRE(setsockopt(client, SOL_SOCKET, SO_LINGER, &linger,
	    sizeof(linger)) == 0);
	ATF_REQUIRE(close(client) == 0);
	ATF_REQUIRE_EQ(0, pthread_join(thread, NULL));
	printf("%zu bytes read, then: %s\n", r.len, strerror(r.error));
	ATF_CHECK_EQ(ECONNRESET, r.error);
	ATF_CHECK_MSG(r.len >= DELIVERY_POINT && r.len <= sizeof(data),
	    "%zu bytes read", r.len);
	ATF_CHECK(!r.wrong);
	close(r.s);
	check_sctp();
}

ATF_TC(unordered);
ATF_TC_HEAD(unordered, tc)
{
	atf_tc_set_md_var(tc, "descr",
	    "Read unordered messages while their fragments arrive");
	atf_tc_set_md_var(tc, "timeout", "60");
}
ATF_TC_BODY(unordered, tc)
{
	partial_delivery(true);
}

ATF_TC(ordered);
ATF_TC_HEAD(ordered, tc)
{
	atf_tc_set_md_var(tc, "descr",
	    "Read ordered messages while their fragments arrive");
	atf_tc_set_md_var(tc, "timeout", "60");
}
ATF_TC_BODY(ordered, tc)
{
	partial_delivery(false);
}

ATF_TC(unordered_abort);
ATF_TC_HEAD(unordered_abort, tc)
{
	atf_tc_set_md_var(tc, "descr",
	    "Abort during the partial delivery of an unordered message");
	atf_tc_set_md_var(tc, "timeout", "60");
}
ATF_TC_BODY(unordered_abort, tc)
{
	partial_delivery_abort(true);
}

ATF_TC(ordered_abort);
ATF_TC_HEAD(ordered_abort, tc)
{
	atf_tc_set_md_var(tc, "descr",
	    "Abort during the partial delivery of an ordered message");
	atf_tc_set_md_var(tc, "timeout", "60");
}
ATF_TC_BODY(ordered_abort, tc)
{
	partial_delivery_abort(false);
}

ATF_TP_ADD_TCS(tp)
{
	ATF_TP_ADD_TC(tp, unordered);
	ATF_TP_ADD_TC(tp, ordered);
	ATF_TP_ADD_TC(tp, unordered_abort);
	ATF_TP_ADD_TC(tp, ordered_abort);

	return (atf_no_error());
}
