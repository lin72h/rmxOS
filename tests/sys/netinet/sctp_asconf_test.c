/*-
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * When a local address is removed, SCTP tells the peer with an ASCONF chunk
 * and repeats the chunk until the peer answers.  In these tests the peer's
 * own addresses are removed from the interface, so no answer ever comes.
 *
 * The addresses are on a tap(4) interface, since SCTP does not use other
 * addresses of a loopback interface.
 */

#include <sys/param.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/time.h>

#include <netinet/in.h>
#include <netinet/sctp.h>
#include <netinet/sctp_uio.h>

#include <arpa/inet.h>

#include <errno.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <atf-c.h>

#define	IFNAME_FILE	"tap.name"
#define	LOCAL_ADDR	"192.0.2.1"	/* stays */
#define	PEER_ADDR1	"192.0.2.2"
#define	PEER_ADDR2	"192.0.2.3"

#define	MAX_RETRANS	5
#define	MIN_TIMEOUTS	3

static void
run(const char *fmt, ...)
{
	char cmd[256];
	va_list ap;

	va_start(ap, fmt);
	vsnprintf(cmd, sizeof(cmd), fmt, ap);
	va_end(ap);
	ATF_REQUIRE_MSG(system(cmd) == 0, "command failed: %s", cmd);
}

static void
get_ifname(char *name, size_t len)
{
	FILE *fp;

	fp = fopen(IFNAME_FILE, "r");
	ATF_REQUIRE_MSG(fp != NULL, "fopen: %s", strerror(errno));
	ATF_REQUIRE(fgets(name, len, fp) != NULL);
	name[strcspn(name, "\n")] = '\0';
	fclose(fp);
}

static void
require_sysctl(const char *name)
{
	size_t len;
	uint32_t val;

	len = sizeof(val);
	ATF_REQUIRE_MSG(sysctlbyname(name, &val, &len, NULL, 0) == 0,
	    "sysctl %s: %s", name, strerror(errno));
	if (val == 0)
		atf_tc_skip("%s is 0", name);
}

static uint32_t
asconf_timeouts(void)
{
	struct sctpstat stat;
	size_t len;

	len = sizeof(stat);
	ATF_REQUIRE_MSG(sysctlbyname("net.inet.sctp.stats", &stat, &len, NULL,
	    0) == 0, "sysctl net.inet.sctp.stats: %s", strerror(errno));
	return (stat.sctps_timoasconf);
}

static int
sctp_socket(void)
{
	int s;

	s = socket(AF_INET, SOCK_STREAM, IPPROTO_SCTP);
	ATF_REQUIRE_MSG(s >= 0, "socket: %s", strerror(errno));
	return (s);
}

static struct sockaddr_in
address(const char *addr, in_port_t port)
{
	struct sockaddr_in sin;

	memset(&sin, 0, sizeof(sin));
	sin.sin_len = sizeof(sin);
	sin.sin_family = AF_INET;
	sin.sin_port = port;
	ATF_REQUIRE(inet_pton(AF_INET, addr, &sin.sin_addr) == 1);
	return (sin);
}

/*
 * Short timers and few retransmissions.  No heartbeats, except those that
 * confirm an address: an unanswered one counts as an error of the association,
 * and one from the peer clears the count.
 */
static void
set_options(int s)
{
	struct sctp_assocparams assoc;
	struct sctp_paddrparams path;
	struct sctp_rtoinfo rto;

	memset(&rto, 0, sizeof(rto));
	rto.srto_initial = 200;
	rto.srto_min = 200;
	rto.srto_max = 500;
	ATF_REQUIRE_MSG(setsockopt(s, IPPROTO_SCTP, SCTP_RTOINFO, &rto,
	    sizeof(rto)) == 0, "SCTP_RTOINFO: %s", strerror(errno));
	memset(&assoc, 0, sizeof(assoc));
	assoc.sasoc_asocmaxrxt = MAX_RETRANS;
	ATF_REQUIRE_MSG(setsockopt(s, IPPROTO_SCTP, SCTP_ASSOCINFO, &assoc,
	    sizeof(assoc)) == 0, "SCTP_ASSOCINFO: %s", strerror(errno));
	memset(&path, 0, sizeof(path));
	path.spp_address.ss_family = AF_INET;
	path.spp_address.ss_len = sizeof(struct sockaddr_in);
	path.spp_flags = SPP_HB_DISABLE;
	ATF_REQUIRE_MSG(setsockopt(s, IPPROTO_SCTP, SCTP_PEER_ADDR_PARAMS,
	    &path, sizeof(path)) == 0, "SCTP_PEER_ADDR_PARAMS: %s",
	    strerror(errno));
}

/*
 * Wait for up to three seconds until all addresses of the peer are confirmed.
 * Returns the number of those that are.
 */
static int
confirmed_addresses(int s)
{
	struct sctp_paddrinfo info;
	struct sockaddr *addrs, *sa;
	socklen_t len;
	int confirmed, i, n, try;

	for (try = 0; ; try++) {
		n = sctp_getpaddrs(s, 0, &addrs);
		ATF_REQUIRE_MSG(n > 0, "sctp_getpaddrs: %s", strerror(errno));
		confirmed = 0;
		sa = addrs;
		for (i = 0; i < n; i++) {
			memset(&info, 0, sizeof(info));
			memcpy(&info.spinfo_address, sa, sa->sa_len);
			len = sizeof(info);
			ATF_REQUIRE_MSG(getsockopt(s, IPPROTO_SCTP,
			    SCTP_GET_PEER_ADDR_INFO, &info, &len) == 0,
			    "SCTP_GET_PEER_ADDR_INFO: %s", strerror(errno));
			if (info.spinfo_state != SCTP_UNCONFIRMED)
				confirmed++;
			sa = (struct sockaddr *)((char *)sa + sa->sa_len);
		}
		sctp_freepaddrs(addrs);
		if (confirmed == n || try == 30)
			return (confirmed);
		usleep(100 * 1000);
	}
}

/*
 * Connect a socket, which is not bound to any address, to a listener that is
 * bound to the given ones.
 */
static void
associate(const char *const *addrs, int naddrs, int *client, int *server)
{
	struct sockaddr_in sin;
	const struct linger linger = { .l_onoff = 1, .l_linger = 0 };
	socklen_t len;
	int i, listener;

	listener = sctp_socket();
	set_options(listener);
	sin = address(addrs[0], 0);
	ATF_REQUIRE_MSG(bind(listener, (struct sockaddr *)&sin,
	    sizeof(sin)) == 0, "bind: %s", strerror(errno));
	len = sizeof(sin);
	ATF_REQUIRE(getsockname(listener, (struct sockaddr *)&sin, &len) == 0);
	for (i = 1; i < naddrs; i++) {
		sin = address(addrs[i], sin.sin_port);
		ATF_REQUIRE_MSG(sctp_bindx(listener, (struct sockaddr *)&sin, 1,
		    SCTP_BINDX_ADD_ADDR) == 0, "sctp_bindx: %s",
		    strerror(errno));
	}
	ATF_REQUIRE(listen(listener, 1) == 0);

	*client = sctp_socket();
	set_options(*client);
	sin = address(addrs[0], sin.sin_port);
	ATF_REQUIRE_MSG(connect(*client, (struct sockaddr *)&sin,
	    sizeof(sin)) == 0, "connect: %s", strerror(errno));
	*server = accept(listener, NULL, NULL);
	ATF_REQUIRE_MSG(*server >= 0, "accept: %s", strerror(errno));
	close(listener);
	/* Closing it leaves no association behind that nobody answers. */
	ATF_REQUIRE(setsockopt(*server, SOL_SOCKET, SO_LINGER, &linger,
	    sizeof(linger)) == 0);
}

/* One message in each direction. */
static void
exchange(int client, int server)
{
	const struct timeval tv = { .tv_sec = 5 };
	int fd[2] = { client, server };
	char c;
	int i;

	for (i = 0; i < 2; i++) {
		ATF_REQUIRE(setsockopt(fd[1 - i], SOL_SOCKET, SO_RCVTIMEO, &tv,
		    sizeof(tv)) == 0);
		ATF_REQUIRE_MSG(send(fd[i], "x", 1, 0) == 1, "send: %s",
		    strerror(errno));
		c = 0;
		ATF_REQUIRE_MSG(recv(fd[1 - i], &c, 1, 0) == 1, "recv: %s",
		    strerror(errno));
		ATF_REQUIRE_EQ('x', c);
	}
}

static void
unanswered_asconf(const char *const *addrs, int naddrs)
{
	static const char *const local[] = { LOCAL_ADDR };
	struct pollfd pfd;
	char c, ifname[32];
	uint32_t before, timeouts;
	int client, i, s, server;

	s = socket(AF_INET, SOCK_STREAM, IPPROTO_SCTP);
	if (s < 0 && errno == EPROTONOSUPPORT)
		atf_tc_skip("SCTP is not loaded");
	ATF_REQUIRE_MSG(s >= 0, "socket: %s", strerror(errno));
	close(s);
	require_sysctl("net.inet.sctp.asconf_enable");
	require_sysctl("net.inet.sctp.auto_asconf");

	run("ifconfig tap create > " IFNAME_FILE);
	get_ifname(ifname, sizeof(ifname));
	run("ifconfig %s inet " LOCAL_ADDR "/24 up", ifname);
	for (i = 0; i < naddrs; i++)
		run("ifconfig %s inet %s/24 alias", ifname, addrs[i]);
	/*
	 * SCTP takes up a new address after two clock ticks.  An association
	 * that is set up earlier has to tell its peer first, and cannot when
	 * it has no other address.
	 */
	usleep(200 * 1000);

	associate(addrs, naddrs, &client, &server);
	exchange(client, server);
	/* An address that is not confirmed is not used for a repetition. */
	ATF_REQUIRE_EQ(naddrs, confirmed_addresses(client));
	(void)confirmed_addresses(server);

	before = asconf_timeouts();
	for (i = 0; i < naddrs; i++)
		run("ifconfig %s inet %s -alias", ifname, addrs[i]);

	/* The association ends when the chunk was repeated too often. */
	pfd.fd = client;
	pfd.events = POLLIN;
	ATF_REQUIRE_MSG(poll(&pfd, 1, 20 * 1000) == 1,
	    "the association did not end");
	ATF_REQUIRE_ERRNO(ETIMEDOUT, recv(client, &c, 1, 0) == -1);
	timeouts = asconf_timeouts() - before;
	printf("%u timeouts of the ASCONF timer\n", timeouts);
	ATF_REQUIRE_MSG(timeouts >= MIN_TIMEOUTS,
	    "%u timeouts of the ASCONF timer, expected at least %d", timeouts,
	    MIN_TIMEOUTS);
	close(client);
	close(server);

	/* SCTP still works. */
	associate(local, nitems(local), &client, &server);
	exchange(client, server);
	close(client);
	close(server);
}

static void
destroy_interface(void)
{
	(void)system("test ! -s " IFNAME_FILE " || "
	    "ifconfig $(cat " IFNAME_FILE ") destroy");
}

ATF_TC_WITH_CLEANUP(one_address);
ATF_TC_HEAD(one_address, tc)
{
	atf_tc_set_md_var(tc, "descr",
	    "Repeat an ASCONF chunk to a peer with one address");
	atf_tc_set_md_var(tc, "require.user", "root");
	atf_tc_set_md_var(tc, "timeout", "30");
}
ATF_TC_BODY(one_address, tc)
{
	static const char *const addrs[] = { PEER_ADDR1 };

	unanswered_asconf(addrs, nitems(addrs));
}
ATF_TC_CLEANUP(one_address, tc)
{
	destroy_interface();
}

ATF_TC_WITH_CLEANUP(two_addresses);
ATF_TC_HEAD(two_addresses, tc)
{
	atf_tc_set_md_var(tc, "descr",
	    "Repeat an ASCONF chunk to a peer with two addresses");
	atf_tc_set_md_var(tc, "require.user", "root");
	atf_tc_set_md_var(tc, "timeout", "30");
}
ATF_TC_BODY(two_addresses, tc)
{
	static const char *const addrs[] = { PEER_ADDR1, PEER_ADDR2 };

	unanswered_asconf(addrs, nitems(addrs));
}
ATF_TC_CLEANUP(two_addresses, tc)
{
	destroy_interface();
}

ATF_TP_ADD_TCS(tp)
{
	ATF_TP_ADD_TC(tp, one_address);
	ATF_TP_ADD_TC(tp, two_addresses);

	return (atf_no_error());
}
