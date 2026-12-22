/*
 * Copyright 2014-2015 iXsystems, Inc.
 * All rights reserved
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted providing that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
 * IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
 * WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
 * DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
 * OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
 * HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
 * STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
 * IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
 * POSSIBILITY OF SUCH DAMAGE.
 *
 */

#include <sys/types.h>
#include <sys/errno.h>
#include <sys/sbuf.h>
#include <mach/mach.h>
#include <mach/notify.h>
#include <xpc/launchd.h>
#include <machine/atomic.h>
#include <assert.h>
#include <os/log.h>
#include <pthread.h>
#include <syslog.h>
#include <stdarg.h>
#include <uuid.h>

#include "xpc_internal.h"

/* The receive buffer on the stack, where every message is read first. */
#define MAX_RECV 8192
/*
 * The largest message libxpc sends or reads on a connection: its msgh_size,
 * header included, receive trailer not. The sender refuses a message over
 * it; the receiver reads one up to it that does not fit MAX_RECV into a
 * buffer of round_msg(msgh_size) plus the audit trailer.
 */
#define XPC_MAX_MESSAGE (1024 * 1024)
_Static_assert(XPC_MAX_MESSAGE % (_ALIGNBYTES + 1) == 0,
    "the cap is a multiple of the message alignment");
#ifdef XPC_CONSUMER_TESTING
#include "../../tests/lib/libxpc/projection.h"
#endif
#define XPC_RECV_SIZE			\
    MAX_RECV - 				\
    sizeof(mach_msg_header_t) - 	\
    sizeof(mach_msg_audit_trailer_t) - 	\
    sizeof(uint64_t) - 			\
    sizeof(size_t)

struct xpc_message {
	mach_msg_header_t header;
	size_t size;
	uint64_t id;
	char data[0];
	mach_msg_trailer_t trailer;
};

/*
 * A request that expects a reply: the same size, ID and nvlist bytes after a
 * body with one port descriptor, which carries a send-once right to the
 * caller's own reply port. The header's reply slot is the one an ordinary
 * message has, so a listener finds the same peer for both.
 */
struct xpc_request_message {
	mach_msg_header_t header;
	mach_msg_body_t body;
	mach_msg_port_descriptor_t reply;
	size_t size;
	uint64_t id;
	char data[0];
};
_Static_assert(offsetof(struct xpc_request_message, size) == 40,
    "request wire: size follows header, body and one port descriptor");

/*
 * The wire of any message (xpc_pipe_send_msg, xpc_pipe_decode). A dictionary
 * without endpoints or files, sent without a reply right, is a simple
 * message: struct xpc_message, the packed list at 40. Any other is complex:
 * the header, a body of n port descriptors (12 bytes each in a user message),
 * padding to a multiple of 8, size and ID, then the list. A request's first
 * descriptor is its send-once reply right (MAKE_SEND_ONCE, received as
 * PORT_SEND_ONCE). Each endpoint's send right follows (COPY_SEND, received as
 * PORT_SEND), in walk order, then each file's descriptor (COPY_SEND, which
 * our kernel takes as a copy of the file: ipc_entry_file_to_port; received as
 * PORT_SEND, a new descriptor with no Mach entry), in walk order. The list
 * holds each endpoint as its index among the endpoint descriptors
 * (NV_TYPE_ENDPOINT) and each file as its index among the file descriptors
 * (NV_TYPE_FD_INDEX): the same list whichever form carries it. The receiver
 * counts each kind from the list, so a message without files keeps op-796's
 * wire. One descriptor is struct xpc_request_message, op-757's request wire.
 */
#define XPC_WIRE_DESCRIPTORS	\
    (sizeof(mach_msg_header_t) + sizeof(mach_msg_body_t))
#define XPC_WIRE_DATA(n)	(_ALIGN(XPC_WIRE_DESCRIPTORS +	\
    (n) * sizeof(mach_msg_port_descriptor_t)) + sizeof(size_t) + sizeof(uint64_t))
_Static_assert(sizeof(mach_msg_port_descriptor_t) == 12,
    "a user port descriptor is 12 bytes");
_Static_assert(offsetof(struct xpc_message, data) == 40,
    "a simple message's list follows header, size and ID");
_Static_assert(XPC_WIRE_DATA(1) == offsetof(struct xpc_request_message, data),
    "one descriptor keeps op-757's request wire");
_Static_assert(XPC_WIRE_DATA(XPC_MAX_ENDPOINTS + XPC_MAX_FDS + 1) < MAX_RECV,
    "every descriptor fits the stack buffer");

struct xpc_recv_message {
	mach_msg_header_t header;
	size_t size;
	uint64_t id;
	char data[XPC_RECV_SIZE];
	mach_msg_audit_trailer_t trailer;
};

static void xpc_copy_description_level(xpc_object_t obj, struct sbuf *sbuf,
    int level);

/* A refused send and a message not read: org.rmxos.xpc, "connection". */
static os_log_t xpc_pipe_log_object;
static pthread_once_t xpc_pipe_log_once = PTHREAD_ONCE_INIT;

static void
xpc_pipe_log_init(void)
{

	xpc_pipe_log_object = os_log_create("org.rmxos.xpc", "connection");
}

static os_log_t
xpc_pipe_log(void)
{

	(void)pthread_once(&xpc_pipe_log_once, xpc_pipe_log_init);
	return (xpc_pipe_log_object);
}

void
fail_log(const char *exp)
{
	syslog(LOG_ERR, "%s", exp);
	//sleep(1);
	//abort();
}

static void nvlist_add_prim(nvlist_t *nv, const char *key, xpc_object_t xobj);

static void
xpc_dictionary_destroy(struct xpc_object *dict)
{
	struct xpc_dict_head *head;
	struct xpc_dict_pair *p, *ptmp;

	head = &dict->xo_dict;

	TAILQ_FOREACH_SAFE(p, head, xo_link, ptmp) {
		TAILQ_REMOVE(head, p, xo_link);
		xpc_release(p->value);
		free(__DECONST(char *, p->key));
		free(p);
	}
}

static void
xpc_array_destroy(struct xpc_object *dict)
{
	struct xpc_object *p, *ptmp;
	struct xpc_array_head *head;

	head = &dict->xo_array;

	TAILQ_FOREACH_SAFE(p, head, xo_link, ptmp) {
		TAILQ_REMOVE(head, p, xo_link);
		p->xo_link.tqe_next = NULL;
		p->xo_link.tqe_prev = NULL;
		xpc_release(p);
	}
}

/*
 * The dictionary's nvlist bytes in a buffer of their own, *size of them, for
 * the caller to free; NULL when the message cannot be sent, with the reason in
 * ports. The list goes on every path, and with it every copy xpc2nv made.
 * ports gets the endpoints' names and the files' descriptors, which stay their
 * objects' (the send copies them).
 */
static void *
xpc_pack(struct xpc_object *xo, size_t *size, struct xpc_port_table *ports)
{
	nvlist_t *nv;
	void *packed;

	ports->xpt_count = 0;
	ports->xpt_taken = 0;
	ports->xpt_fd_count = 0;
	ports->xpt_depth = 0;
	ports->xpt_refused[0] = '\0';
	nv = xpc2nv(xo, ports);
	if (ports->xpt_refused[0] != '\0') {
		nvlist_destroy(nv);
		return (NULL);
	}
	packed = nv != NULL ? nvlist_pack_buffer(nv, NULL, size) : NULL;
	nvlist_destroy(nv);
	if (packed == NULL)
		(void)strlcpy(ports->xpt_refused, "no memory for its list",
		    sizeof(ports->xpt_refused));
	return (packed);
}

/* A received list, only when it is a dictionary. */
static nvlist_t *
xpc_unpack(void *buf, size_t size)
{
	nvlist_t *nv;
#ifdef XPC_CONSUMER_TESTING
	op500_unpack(buf, size);
#endif

	nv = nvlist_unpack(buf, size);
	if (nv != NULL && nvlist_type(nv) != NV_TYPE_NVLIST_DICTIONARY) {
		nvlist_destroy(nv);
		nv = NULL;
	}
	return (nv);
}

void
xpc_object_destroy(struct xpc_object *xo)
{
	if (xo->xo_xpc_type == _XPC_TYPE_CONNECTION) {
		xpc_connection_destroy((struct xpc_connection *)xo);
		return;
	}

	if (xo->xo_xpc_type == _XPC_TYPE_DICTIONARY)
		xpc_dictionary_destroy(xo);

	if (xo->xo_xpc_type == _XPC_TYPE_ARRAY)
		xpc_array_destroy(xo);

	/* Strings, data and descriptors own their buffer or duplicate. */
	if (xo->xo_xpc_type == _XPC_TYPE_STRING ||
	    xo->xo_xpc_type == _XPC_TYPE_DATA)
		free((void *)xo->xo_ptr);

	if (xo->xo_xpc_type == _XPC_TYPE_FD)
		(void)close(xo->xo_fd);

	/* Its send right, or the dead name it became; other endpoints borrow. */
	if (xo->xo_xpc_type == _XPC_TYPE_ENDPOINT &&
	    (xo->xo_flags & _XPC_OWNS_PORT) != 0 && xo->xo_port != MACH_PORT_NULL)
		(void)mach_port_deallocate(mach_task_self(), xo->xo_port);

	if (xo->xo_reply_port != MACH_PORT_NULL)
		(void)mach_port_deallocate(mach_task_self(), xo->xo_reply_port);
	/* Unused: tell the requester that no reply will come. */
	if (xo->xo_xpc_type == _XPC_TYPE_DICTIONARY &&
	    xo->xo_reply_once != MACH_PORT_NULL)
		xpc_pipe_release_reply(xo->xo_reply_once, xo->xo_seqid);
	free(xo->xo_audit_token);
	free(xo);
}

xpc_object_t
xpc_retain(xpc_object_t obj)
{
	struct xpc_object *xo;

	xo = obj;
	if (xo->xo_flags & _XPC_GLOBAL_OBJECT_FLAG)
		return (obj);

	atomic_add_int(&xo->xo_refcnt, 1);
	return (obj);
}

void
xpc_release(xpc_object_t obj)
{
	struct xpc_object *xo;

	xo = obj;
	if (xo->xo_flags & _XPC_GLOBAL_OBJECT_FLAG)
		return;

	if (atomic_fetchadd_int(&xo->xo_refcnt, -1) > 1)
		return;

	xpc_object_destroy(xo);
}

static const char *xpc_errors[] = {
	"No Error Found",
	"No Memory",
	"Invalid Argument",
	"No Such Process"
};


const char *
xpc_strerror(int error)
{

	if (error > EXMAX || error < 0)
		return "BAD ERROR";
	return (xpc_errors[error]);
}

char *
xpc_copy_description(xpc_object_t obj)
{
	char *result;
	struct sbuf *sbuf;

	sbuf = sbuf_new_auto();
	if (sbuf == NULL)
		return (NULL);
	xpc_copy_description_level(obj, sbuf, 0);
	sbuf_finish(sbuf);
	result = strdup(sbuf_data(sbuf));
	sbuf_delete(sbuf);

	return (result);
}

static void
xpc_copy_description_level(xpc_object_t obj, struct sbuf *sbuf, int level)
{
	struct xpc_object *xo = obj;
	struct uuid *id;
	char *uuid_str;
	uint32_t uuid_status;

	if (obj == NULL) {
		sbuf_printf(sbuf, "<null value>\n");
		return;
	}

	sbuf_printf(sbuf, "(%s) ", _xpc_get_type_name(obj));

	switch (xo->xo_xpc_type) {
	case _XPC_TYPE_DICTIONARY:
		sbuf_printf(sbuf, "\n");
		xpc_dictionary_apply(xo, ^(const char *k, xpc_object_t v) {
			sbuf_printf(sbuf, "%*s\"%s\": ", level * 4, " ", k);
			xpc_copy_description_level(v, sbuf, level + 1);
			return ((bool)true);
		});
		break;

	case _XPC_TYPE_ARRAY:
		sbuf_printf(sbuf, "\n");
		xpc_array_apply(xo, ^(size_t idx, xpc_object_t v) {
			sbuf_printf(sbuf, "%*s%ld: ", level * 4, " ", idx);
			xpc_copy_description_level(v, sbuf, level + 1);
			return ((bool)true);
		});
		break;

	case _XPC_TYPE_BOOL:
		sbuf_printf(sbuf, "%s\n",
		    xpc_bool_get_value(obj) ? "true" : "false");
		break;

	case _XPC_TYPE_STRING:
		sbuf_printf(sbuf, "\"%s\"\n",
		    xpc_string_get_string_ptr(obj));
		break;

	case _XPC_TYPE_INT64:
		sbuf_printf(sbuf, "%lld\n",
		    xpc_int64_get_value(obj));
		break;

	case _XPC_TYPE_UINT64:
		sbuf_printf(sbuf, "0x%llx\n",
		    xpc_uint64_get_value(obj));
		break;

	case _XPC_TYPE_DATE:
		sbuf_printf(sbuf, "%llu\n",
		    xpc_date_get_value(obj));
		break;	

	case _XPC_TYPE_UUID:
		id = (struct uuid *)xpc_uuid_get_bytes(obj);
		uuid_to_string(id, &uuid_str, &uuid_status);
		sbuf_printf(sbuf, "%s\n", uuid_str);
		free(uuid_str);
		break;

	case _XPC_TYPE_ENDPOINT:
		sbuf_printf(sbuf, "<%d>\n", xo->xo_int);
		break;

	case _XPC_TYPE_NULL:
		sbuf_printf(sbuf, "<null>\n");
		break;
	}
}

struct _launch_data {
	uint64_t type;
	union {
		struct {
			union {
				launch_data_t *_array;
				char *string;
				void *opaque;
				int64_t __junk;
			};
			union {
				uint64_t _array_cnt;
				uint64_t string_len;
				uint64_t opaque_size;
			};
		};
		int64_t fd;
		uint64_t  mp;
		uint64_t err;
		int64_t number;
		uint64_t boolean; /* We'd use 'bool' but this struct needs to be used under Rosetta, and sizeof(bool) is different between PowerPC and Intel */
		double float_num;
	};
};

static uint8_t ld_to_xpc_type[] = {
	_XPC_TYPE_INVALID,
	_XPC_TYPE_DICTIONARY,
	_XPC_TYPE_ARRAY,
	_XPC_TYPE_FD,
	_XPC_TYPE_UINT64,
	_XPC_TYPE_DOUBLE,
	_XPC_TYPE_BOOL,
	_XPC_TYPE_STRING,
	_XPC_TYPE_DATA,
	_XPC_TYPE_ERROR,
	_XPC_TYPE_ENDPOINT
};
	
xpc_object_t
ld2xpc(launch_data_t ld)
{
	struct xpc_object *xo;
	xpc_u val;


	if (ld->type > LAUNCH_DATA_MACHPORT)
		return (NULL);
	if (ld->type == LAUNCH_DATA_STRING || ld->type == LAUNCH_DATA_OPAQUE) {
		val.str = malloc(ld->string_len);
		if (val.str == NULL)
			return (NULL);
		memcpy(__DECONST(void *, val.str), ld->string, ld->string_len);
		xo = _xpc_prim_create(ld_to_xpc_type[ld->type], val, ld->string_len);
		if (xo == NULL)
			free(__DECONST(void *, val.str));
	} else if (ld->type == LAUNCH_DATA_BOOL) {
		xo = xpc_bool_create((bool)ld->boolean);
	} else if (ld->type == LAUNCH_DATA_ARRAY) {
		xo = xpc_array_create(NULL, 0);
		if (xo == NULL)
			return (NULL);
		for (uint64_t i = 0; i < ld->_array_cnt; i++) {
			xpc_object_t item = ld2xpc(ld->_array[i]);
			if (item == NULL) {
				xpc_release(xo);
				return (NULL);
			}
			xpc_array_append_value(xo, item);
			xpc_release(item);
		}
	} else if (ld->type == LAUNCH_DATA_FD) {
		/* An fd object owns a duplicate; launch_data keeps its own. */
		xo = xpc_fd_create(ld->fd);
	} else {
		val.ui = ld->mp;
		xo = _xpc_prim_create(ld_to_xpc_type[ld->type], val, ld->string_len);	
	}
	return (xo);
}

/*
 * rmxOS has no code signing, so no process has an entitlement: NULL, as for
 * an entitlement a process lacks. launchd refuses an attach on it
 * (xpc_process_attach in sbin/launchd/core.c).
 */
xpc_object_t
xpc_copy_entitlement_for_token(const char *key __unused, audit_token_t *token __unused)
{

	return (NULL);
}


int
xpc_pipe_routine_reply(xpc_object_t xobj __unused)
{
	return (ENOTSUP);
}

/*
 * After a failed send, whether the header's destination right is still the
 * sender's, by the stage of our kernel's send path that refused the message
 * (sys/compat/mach/ipc: mach_msg_send runs ipc_kmsg_get, ipc_kmsg_copyin's
 * header then body stages, then ipc_mqueue_send):
 * - ipc_kmsg_get refuses before any right is copied in: MACH_SEND_TOO_LARGE,
 *   _NO_BUFFER, _INVALID_DATA. (Its MACH_SEND_MSG_TOO_SMALL never holds for
 *   a message built here, at least a header and a multiple of 8 bytes.)
 * - ipc_kmsg_copyin_header refuses before its copyin, or after undoing it:
 *   MACH_SEND_INVALID_HEADER, _INVALID_DEST, _INVALID_REPLY,
 *   _INVALID_NOTIFY. Its one undo failure (MACH_SEND_INVALID_RIGHT) needs a
 *   valid reply name in the header, which a reply has not.
 * - ipc_kmsg_copyin_body destroys the header's rights before it returns
 *   (ipc_kmsg_clean_partial): MACH_SEND_INVALID_RIGHT, _INVALID_TYPE,
 *   _MSG_TOO_SMALL, _INVALID_MEMORY, and MACH_MSG_VM_KERNEL alone (inside
 *   MACH_MSG_MASK). A destroyed send-once right tells its receiver that no
 *   reply will come, and its name is free again before the send returns:
 *   released again, it would release whatever right has the name by then.
 * - ipc_mqueue_send's MACH_SEND_INTERRUPTED comes after copyin, and the
 *   kernel then gives the message back to its sender (mach_msg_send's
 *   ipc_kmsg_copyout_pseudo): each right in it, the destination's with the
 *   others, is the sender's again under a move disposition, so the message
 *   is the sender's: kept. libmach sends it again unless the send asks for
 *   MACH_SEND_INTERRUPT, as only xpc_pipe_send_files does, which sends it
 *   again too and returns this code only when it gives up. A send-once
 *   destination never waits there, so a reply never sees it.
 *   MACH_SEND_TIMED_OUT gives the message back the same way, but no send
 *   here sets MACH_SEND_TIMEOUT, and it is sorted with the codes below.
 * A code from no stage of the send path (not a send error, system 4
 * subsystem 0) left the message unread: kept. Every other send error is
 * taken: a right kept by mistake leaks, a name released twice may not be
 * this sender's any more.
 * The body stage has its own MACH_SEND_TOO_LARGE and MACH_SEND_NO_BUFFER,
 * both from an out-of-line port array (ipc_kmsg_copyin_ool_ports_descriptor:
 * a count over INT_MAX / sizeof(mach_port_t), and ipc_kmsg_ool_ports_alloc's
 * failed allocation), returned after ipc_kmsg_clean_partial has destroyed
 * the header's rights. So this sort holds only while libxpc's replies carry
 * port descriptors alone, as they do: none carries an out-of-line array.
 */
static bool
xpc_send_kept(kern_return_t kr)
{
	kern_return_t code;

	code = kr & ~MACH_MSG_MASK;
	switch (code) {
	case MACH_SEND_TOO_LARGE:
	case MACH_SEND_NO_BUFFER:
	case MACH_SEND_INVALID_DATA:
	case MACH_SEND_INVALID_HEADER:
	case MACH_SEND_INVALID_DEST:
	case MACH_SEND_INVALID_REPLY:
	case MACH_SEND_INVALID_NOTIFY:
	case MACH_SEND_INTERRUPTED:
		return (true);
	}
	if (code == 0 || (err_get_system(kr) == 0x4 && err_get_sub(kr) == 0))
		return (false);
	return (true);
}

/*
 * Whether a message the kernel gave back is laid out as xpc_pipe_send_msg
 * built it: its size, complex, ndesc port descriptors. The last nfiles
 * slots are its files.
 */
static bool
xpc_pipe_returned_layout(const mach_msg_header_t *header,
    mach_msg_size_t size, size_t ndesc)
{
	const mach_msg_port_descriptor_t *desc;
	size_t i;

	if (header->msgh_size != size ||
	    (header->msgh_bits & MACH_MSGH_BITS_COMPLEX) == 0 ||
	    ((const mach_msg_body_t *)(header + 1))->msgh_descriptor_count !=
	    ndesc)
		return (false);
	desc = (const mach_msg_port_descriptor_t *)((const char *)header +
	    XPC_WIRE_DESCRIPTORS);
	for (i = 0; i < ndesc; i++)
		if (desc[i].type != MACH_MSG_PORT_DESCRIPTOR)
			return (false);
	return (true);
}

/*
 * A file slot of a message given back holds a descriptor made for the
 * message: a valid name under a move disposition, not the fd object's own
 * descriptor (which stays open while the message holds the object).
 */
static bool
xpc_pipe_made_file(const mach_msg_port_descriptor_t *slot, int own)
{

	return (slot->disposition == MACH_MSG_TYPE_PORT_SEND &&
	    MACH_PORT_VALID(slot->name) && (int)slot->name != own);
}

/*
 * Releases what a message the kernel gave back holds: the header's copy of
 * the destination right (when dst_type copied or made it; a moved one stays
 * the caller's), the local right, each other slot's right under a move
 * disposition (the send-once reply right, each endpoint's), and each file
 * slot's descriptor made for the message. A slot whose right the kernel's
 * copyout lost holds MACH_PORT_NULL or MACH_PORT_DEAD, and is skipped.
 */
static void
xpc_pipe_release_returned(mach_msg_header_t *header,
    mach_msg_type_name_t dst_type, size_t ndesc, size_t nfiles,
    const int *fds)
{
	mach_msg_port_descriptor_t *desc;
	mach_msg_type_name_t type;
	size_t i;

	type = MACH_MSGH_BITS_REMOTE(header->msgh_bits);
	if (dst_type != MACH_MSG_TYPE_MOVE_SEND &&
	    dst_type != MACH_MSG_TYPE_MOVE_SEND_ONCE &&
	    (type == MACH_MSG_TYPE_PORT_SEND ||
	    type == MACH_MSG_TYPE_PORT_SEND_ONCE) &&
	    MACH_PORT_VALID(header->msgh_remote_port))
		(void)mach_port_deallocate(mach_task_self(),
		    header->msgh_remote_port);
	type = MACH_MSGH_BITS_LOCAL(header->msgh_bits);
	if ((type == MACH_MSG_TYPE_PORT_SEND ||
	    type == MACH_MSG_TYPE_PORT_SEND_ONCE) &&
	    MACH_PORT_VALID(header->msgh_local_port))
		(void)mach_port_deallocate(mach_task_self(),
		    header->msgh_local_port);
	desc = (mach_msg_port_descriptor_t *)((char *)header +
	    XPC_WIRE_DESCRIPTORS);
	for (i = 0; i < ndesc - nfiles; i++)
		if ((desc[i].disposition == MACH_MSG_TYPE_PORT_SEND ||
		    desc[i].disposition == MACH_MSG_TYPE_PORT_SEND_ONCE) &&
		    MACH_PORT_VALID(desc[i].name))
			(void)mach_port_deallocate(mach_task_self(),
			    desc[i].name);
	for (i = 0; i < nfiles; i++)
		if (xpc_pipe_made_file(&desc[ndesc - nfiles + i], fds[i]))
			(void)close((int)desc[ndesc - nfiles + i].name);
}

/*
 * The send of a message that carries files (xpc_pipe_send_msg: header, a
 * body of ndesc port descriptors whose last nfiles are files, fds[i] the fd
 * object's own descriptor in file slot i, as a copy).
 *
 * An interrupted send (ipc_mqueue_send: MACH_SEND_INTERRUPTED) gives the
 * message back to its sender (ipc_kmsg_copyout_pseudo). Each right in it
 * comes back under a move disposition, which a send again moves back. Each
 * file comes back as a new descriptor of the sender's, made for the message
 * (ipc_entry_port_to_file). Our kernel carries a file in a port descriptor
 * without taking the sender's descriptor (ipc_object_copyin), so a send
 * again as libmach's for mach_msg_send would leave each of those open. This
 * send asks for the code (MACH_SEND_INTERRUPT); on it, it closes each
 * descriptor made for the message, puts the fd object's own descriptor back
 * in its slot with MACH_MSG_TYPE_COPY_SEND, and sends again. So after any
 * send the sender holds the descriptors it held before, and each fd object
 * keeps its own.
 *
 * It gives up on a message given back that it cannot send again as built: a
 * copyout that lost a right (MACH_SEND_INTERRUPTED with MACH_MSG_IPC_SPACE
 * or _IPC_KERNEL), a layout other than the one built, or a file slot not
 * holding a descriptor made for the message. It then releases what the
 * message holds (xpc_pipe_release_returned), unless the layout differs:
 * then it releases nothing, as a name released by mistake may be another
 * right's. A send again that the kernel refuses also gives up. Refused
 * before it took anything (xpc_send_kept), the message holds what came
 * back, with the fd objects' own descriptors as copies, and that is
 * released. Refused at its body stage, the kernel destroyed the header's
 * rights and the descriptors it had copied in, and left the rest, which
 * this sender cannot tell apart: none is released.
 */
static kern_return_t
xpc_pipe_send_files(mach_msg_header_t *header, mach_msg_size_t size,
    mach_msg_type_name_t dst_type, size_t ndesc, size_t nfiles,
    const int *fds)
{
	mach_msg_port_descriptor_t *files;
	kern_return_t kr;
	bool back, made;
	size_t i;

	files = (mach_msg_port_descriptor_t *)((char *)header +
	    XPC_WIRE_DESCRIPTORS) + (ndesc - nfiles);
	back = false;
	for (;;) {
		kr = mach_msg(header, MACH_SEND_MSG | MACH_SEND_INTERRUPT, size,
		    0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
		if ((kr & ~MACH_MSG_MASK) != MACH_SEND_INTERRUPTED)
			break;
		back = true;
		if (!xpc_pipe_returned_layout(header, size, ndesc)) {
			os_log_error(xpc_pipe_log(),
			    "send given up: an interrupted message came back as 0x%x laid out otherwise; nothing released",
			    kr);
			return (kr);
		}
		made = true;
		for (i = 0; i < nfiles; i++)
			made = made && xpc_pipe_made_file(&files[i], fds[i]);
		if (kr != MACH_SEND_INTERRUPTED || !made)
			break;
		for (i = 0; i < nfiles; i++) {
			(void)close((int)files[i].name);
			files[i].name = fds[i];
			files[i].disposition = MACH_MSG_TYPE_COPY_SEND;
		}
	}
	if (kr == KERN_SUCCESS || !back)
		return (kr);
	if ((kr & ~MACH_MSG_MASK) == MACH_SEND_INTERRUPTED || xpc_send_kept(kr))
		xpc_pipe_release_returned(header, dst_type, ndesc, nfiles, fds);
	os_log_error(xpc_pipe_log(),
	    "send given up after an interrupted send: 0x%x", kr);
	return (kr);
}

/*
 * One pipe message: dst (by dst_type) gets the dictionary, with a send right
 * made from local in the header's reply slot when local is not null. When
 * reply is not null, a send-once right made from it is the first body port
 * descriptor; each endpoint in the dictionary, at any depth, follows as a
 * copy of its send right, then each file as a copy of its descriptor (the
 * wire: XPC_WIRE_DATA). 0 only when the kernel took the message and every
 * right and file it names. The endpoints and files keep their own rights and
 * descriptors whether or not the send succeeds, as do local and reply (made,
 * not moved), and dst when dst_type copies it. A send the kernel interrupts
 * is sent again (libmach does it for a message without files,
 * xpc_pipe_send_files for one with), so after any send the sender holds the
 * descriptors it held before. After a failure, *kept (when not null) says
 * whether dst's right is still the caller's: always after a refusal here
 * (the pack, more than XPC_MAX_ENDPOINTS endpoints or XPC_MAX_FDS files,
 * over the cap, no buffer), and after a kernel failure only by its stage
 * (xpc_send_kept).
 */
static int
xpc_pipe_send_msg(xpc_object_t xobj, mach_port_t dst,
    mach_msg_type_name_t dst_type, mach_port_t local, uint64_t id,
    mach_port_t reply, bool *kept)
{
	struct xpc_object *xo;
	struct xpc_port_table ports;
	mach_msg_port_descriptor_t *desc;
	mach_msg_header_t *header;
	size_t size, msg_size, offset, ndesc, i;
	void *packed;
	kern_return_t kr;
	int err;

	xo = xobj;
	assert(xo->xo_xpc_type == _XPC_TYPE_DICTIONARY);
	if (kept != NULL)
		*kept = true;

	/* Packed once per send, into its own buffer, then copied in. */
	if ((packed = xpc_pack(xo, &size, &ports)) == NULL) {
		os_log_error(xpc_pipe_log(), "send refused: %{public}s",
		    ports.xpt_refused);
		return (EINVAL);
	}

	if (ports.xpt_count > XPC_MAX_ENDPOINTS) {
		os_log_error(xpc_pipe_log(),
		    "send refused: a message with %zu endpoints is over the cap of %u endpoints",
		    ports.xpt_count, (unsigned)XPC_MAX_ENDPOINTS);
		free(packed);
		return (EMSGSIZE);
	}
	if (ports.xpt_fd_count > XPC_MAX_FDS) {
		os_log_error(xpc_pipe_log(),
		    "send refused: a message with %zu file descriptors is over the cap of %u file descriptors",
		    ports.xpt_fd_count, (unsigned)XPC_MAX_FDS);
		free(packed);
		return (EMSGSIZE);
	}
	ndesc = ports.xpt_count + ports.xpt_fd_count +
	    (reply != MACH_PORT_NULL ? 1 : 0);
	offset = ndesc == 0 ? offsetof(struct xpc_message, data) :
	    XPC_WIRE_DATA(ndesc);
	/*
	 * The receiver reads any message up to XPC_MAX_MESSAGE, by the same
	 * arithmetic (xpc_pipe_receive). The cap is a multiple of the message
	 * alignment, so the aligned size is within it when the bytes are.
	 */
	if (size > XPC_MAX_MESSAGE - offset) {
		os_log_error(xpc_pipe_log(),
		    "send refused: a message of %zu bytes is over the cap of %u bytes",
		    size + offset, (unsigned)XPC_MAX_MESSAGE);
		free(packed);
		return (EMSGSIZE);
	}
	msg_size = _ALIGN(size + offset);
	if ((header = calloc(1, msg_size)) == NULL) {
		free(packed);
		return (ENOMEM);
	}
	memcpy((char *)header + offset, packed, size);
	free(packed);

	header->msgh_size = msg_size;
	header->msgh_bits = MACH_MSGH_BITS(dst_type, MACH_MSG_TYPE_MAKE_SEND);
	header->msgh_remote_port = dst;
	header->msgh_local_port = local;
	header->msgh_id = reply == MACH_PORT_NULL ? XPC_PIPE_MESSAGE_ID :
	    XPC_PIPE_PEER_PORT_REQUEST_ID;
	if (ndesc != 0) {
		header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
		((mach_msg_body_t *)(header + 1))->msgh_descriptor_count = ndesc;
		desc = (mach_msg_port_descriptor_t *)((char *)header +
		    XPC_WIRE_DESCRIPTORS);
		if (reply != MACH_PORT_NULL) {
			desc->name = reply;
			desc->disposition = MACH_MSG_TYPE_MAKE_SEND_ONCE;
			desc->type = MACH_MSG_PORT_DESCRIPTOR;
			desc++;
		}
		for (i = 0; i < ports.xpt_count; i++, desc++) {
			desc->name = ports.xpt_names[i];
			desc->disposition = MACH_MSG_TYPE_COPY_SEND;
			desc->type = MACH_MSG_PORT_DESCRIPTOR;
		}
		for (i = 0; i < ports.xpt_fd_count; i++, desc++) {
			desc->name = ports.xpt_fds[i];
			desc->disposition = MACH_MSG_TYPE_COPY_SEND;
			desc->type = MACH_MSG_PORT_DESCRIPTOR;
		}
	}
	/* Size and ID end at the list, after 4 bytes of padding for an even count. */
	memcpy((char *)header + offset - sizeof(uint64_t) - sizeof(size_t),
	    &size, sizeof(size_t));
	memcpy((char *)header + offset - sizeof(uint64_t), &id, sizeof(uint64_t));
	/*
	 * libmach sends a message without files again after an interrupted
	 * send, which is right for every right it carries (each came back
	 * under a move disposition); one with files is sent by
	 * xpc_pipe_send_files, which also puts each file slot back.
	 */
	if (ports.xpt_fd_count == 0)
		kr = mach_msg_send(header);
	else
		kr = xpc_pipe_send_files(header, (mach_msg_size_t)msg_size,
		    dst_type, ndesc, ports.xpt_fd_count, ports.xpt_fds);
	/* Success is the whole code: MACH_MSG_VM_KERNEL alone is in the mask. */
	if (kr != KERN_SUCCESS) {
		err = (kr == KERN_INVALID_TASK || kr == MACH_SEND_INVALID_DEST) ? EPIPE : EINVAL;
		if (kept != NULL)
			*kept = xpc_send_kept(kr);
	} else {
		err = 0;
		if (kept != NULL)
			*kept = false;
	}
	free(header);
	return (err);
}

__private_extern__ int
xpc_pipe_send(xpc_object_t xobj, mach_port_t dst, mach_port_t local,
    uint64_t id)
{

	return (xpc_pipe_send_msg(xobj, dst, MACH_MSG_TYPE_COPY_SEND, local, id,
	    MACH_PORT_NULL, NULL));
}

/* A request whose reply is to come to the receive right reply. */
__private_extern__ int
xpc_pipe_send_request(xpc_object_t xobj, mach_port_t dst, mach_port_t local,
    uint64_t id, mach_port_t reply)
{

	return (xpc_pipe_send_msg(xobj, dst, MACH_MSG_TYPE_COPY_SEND, local, id,
	    reply, NULL));
}

/*
 * A reply on its request's send-once right. 0: the kernel took the right
 * with the message. Otherwise *kept says whose the right is: the caller's
 * to release (live or dead) after a refusal here or at the kernel's header
 * stage; gone after the kernel's body stage refused the message, which
 * destroyed the right and told the requester (xpc_send_kept).
 */
__private_extern__ int
xpc_pipe_send_reply(xpc_object_t xobj, mach_port_t sonce, mach_port_t local,
    uint64_t id, bool *kept)
{

	return (xpc_pipe_send_msg(xobj, sonce, MACH_MSG_TYPE_MOVE_SEND_ONCE,
	    local, id, MACH_PORT_NULL, kept));
}

#define LOG(...)	\
	do {            \
	syslog(LOG_ERR, "%s:%u: ", __FILE__, __LINE__);	\
	syslog(LOG_ERR, __VA_ARGS__);					\
	} while (0)

/*
 * Whether a received name holds right (a send right in an endpoint's slot, a
 * send-once right in a request's), or the dead name that right became. Our
 * kernel also carries a passable file in a port descriptor of either kind
 * (ipc_object_copyin, ipc_entry_file_to_port) and copies it out as a new
 * descriptor with no Mach entry, which keeps the descriptor's disposition and
 * for which mach_port_mod_refs answers KERN_INVALID_NAME. A change of 0
 * changes no count, and the call is a trap: no MIG reply port. It is not
 * without effect: on a right whose port has died, the kernel turns the
 * entry into the dead name (ipc_right_check) and answers KERN_INVALID_RIGHT,
 * and the second call finds that dead name.
 */
static bool
xpc_name_holds(mach_port_t name, mach_port_right_t right)
{
	kern_return_t kr;

	kr = mach_port_mod_refs(mach_task_self(), name, right, 0);
	if (kr == KERN_SUCCESS)
		return (true);
	return (kr == KERN_INVALID_RIGHT &&
	    mach_port_mod_refs(mach_task_self(), name,
	    MACH_PORT_RIGHT_DEAD_NAME, 0) == KERN_SUCCESS);
}

/*
 * Whether a name received in a PORT_SEND descriptor is what an endpoint
 * holds: a send right, or the dead name a send right became; null and
 * MACH_PORT_DEAD hold nothing.
 */
static bool
xpc_endpoint_name_valid(mach_port_t name)
{

	return (!MACH_PORT_VALID(name) ||
	    xpc_name_holds(name, MACH_PORT_RIGHT_SEND));
}

/*
 * Whether a name received in a file's PORT_SEND descriptor is a file: an
 * open descriptor with no Mach entry (mach_port_mod_refs answers
 * KERN_INVALID_NAME), as our kernel copies a file out
 * (ipc_entry_port_to_file, which installs it at 16 or above). Null names no
 * file, even with descriptor 0 open, and a send right or a dead name in a
 * file's slot is no file.
 */
static bool
xpc_fd_slot_valid(mach_port_t name)
{

	return (MACH_PORT_VALID(name) &&
	    mach_port_mod_refs(mach_task_self(), name, MACH_PORT_RIGHT_SEND, 0) ==
	    KERN_INVALID_NAME && fcntl((int)name, F_GETFD) != -1);
}

/*
 * A successful receive owns the header right, a request's send-once right,
 * each endpoint's send right and each file until this helper transfers them.
 * The message is refused (EINVAL), with each of its rights and files released
 * once by mach_msg_destroy, before any object owns one: a complex message is
 * a request's PORT_SEND_ONCE descriptor first, or none, then up to
 * XPC_MAX_ENDPOINTS + XPC_MAX_FDS PORT_SEND descriptors, at least one
 * descriptor in all. The request's descriptor holds a send-once right or the
 * dead name it became. The list says how many of the PORT_SEND descriptors
 * are endpoints and how many files (nv_slots_valid): it must name each
 * endpoint index and each file index once, from 0, the two counts adding up
 * to the PORT_SEND descriptors. The endpoints' descriptors come first, each a
 * send right or a dead name (xpc_name_holds: a file there is closed by
 * mach_msg_destroy); the files' follow, each a file (xpc_fd_slot_valid). Each
 * file is made close-on-exec before an object owns it. *idp gets the
 * message's ID. The sender of a refused request is told so on its send-once
 * right, when the request got as far as its number (xpc_pipe_release_reply).
 */
static int
xpc_pipe_decode(struct xpc_recv_message *message, size_t capacity,
    bool own_reply, xpc_object_t *result, uint64_t *idp)
{
	mach_msg_header_t *request = &message->header;
	mach_msg_port_descriptor_t *desc, *fds, *reply;
	struct xpc_port_table ports;
	mach_msg_audit_trailer_t *tr;
	struct xpc_object *xo;
	audit_token_t *token;
	nvlist_t *nv;
	size_t body = round_msg(request->msgh_size);
	size_t offset, size, ndesc, i;
	uint64_t id;
	mach_port_t sonce;
	char *base;
	int error;

	base = (char *)message;
	error = EINVAL;
	id = 0;
	reply = NULL;
	sonce = MACH_PORT_NULL;
	ports.xpt_count = 0;
	ports.xpt_taken = 0;
	ports.xpt_fd_count = 0;
	desc = NULL;
	ndesc = 0;
	if (body < request->msgh_size || body > capacity ||
	    capacity - body < sizeof(*tr))
		goto invalid;
	if (request->msgh_bits & MACH_MSGH_BITS_COMPLEX) {
		if (request->msgh_size < XPC_WIRE_DESCRIPTORS)
			goto invalid;
		ndesc = ((mach_msg_body_t *)(request + 1))->msgh_descriptor_count;
		if (ndesc == 0 || ndesc > XPC_MAX_ENDPOINTS + XPC_MAX_FDS + 1)
			goto invalid;
		offset = XPC_WIRE_DATA(ndesc);
		if (request->msgh_size < offset)
			goto invalid;
		memcpy(&id, base + offset - sizeof(uint64_t), sizeof(uint64_t));
		desc = (mach_msg_port_descriptor_t *)(base + XPC_WIRE_DESCRIPTORS);
		if (desc->type == MACH_MSG_PORT_DESCRIPTOR &&
		    desc->disposition == MACH_MSG_TYPE_PORT_SEND_ONCE) {
			if (!MACH_PORT_VALID(desc->name) ||
			    !xpc_name_holds(desc->name, MACH_PORT_RIGHT_SEND_ONCE))
				goto invalid;
			sonce = desc->name;
			reply = desc;
			desc++;
			ndesc--;
		}
		for (i = 0; i < ndesc; i++)
			if (desc[i].type != MACH_MSG_PORT_DESCRIPTOR ||
			    desc[i].disposition != MACH_MSG_TYPE_PORT_SEND)
				goto invalid;
	} else {
		offset = offsetof(struct xpc_message, data);
		if (request->msgh_size < offset)
			goto invalid;
		memcpy(&id, base + offset - sizeof(uint64_t), sizeof(uint64_t));
	}
	memcpy(&size, base + offset - sizeof(uint64_t) - sizeof(size_t),
	    sizeof(size_t));
	if (size > request->msgh_size - offset)
		goto invalid;
	tr = (mach_msg_audit_trailer_t *)(base + body);
	if (tr->msgh_trailer_type != MACH_MSG_TRAILER_FORMAT_0 ||
	    tr->msgh_trailer_size < sizeof(*tr) ||
	    tr->msgh_trailer_size > capacity - body)
		goto invalid;
	nv = xpc_unpack(base + offset, size);
	if (nv == NULL)
		goto invalid;
	if (!nv_slots_valid(nv, ndesc, &ports))
		goto invalid_list;
	for (i = 0; i < ports.xpt_count; i++) {
		if (!xpc_endpoint_name_valid(desc[i].name))
			goto invalid_list;
		ports.xpt_names[i] = desc[i].name;
	}
	fds = desc == NULL ? NULL : desc + ports.xpt_count;
	for (i = 0; i < ports.xpt_fd_count; i++) {
		if (!xpc_fd_slot_valid(fds[i].name))
			goto invalid_list;
		ports.xpt_fds[i] = (int)fds[i].name;
	}
	for (i = 0; i < ports.xpt_fd_count; i++)
		if (fcntl(ports.xpt_fds[i], F_SETFD, FD_CLOEXEC) == -1)
			goto invalid_list;
	token = malloc(sizeof(*token));
#ifdef XPC_CONSUMER_TESTING
	if (op746_audit_alloc_fail()) {
		free(token);
		token = NULL;
	}
#endif
	if (token == NULL) {
		/* No object owns a right yet: the message's go once, below. */
		error = ENOMEM;
		goto invalid_list;
	}
	memcpy(token, &tr->msgh_audit, sizeof(*token));
	/*
	 * The endpoints' rights and the files pass to nv2xpc: the message names
	 * them no more, so a mach_msg_destroy from here releases only its header
	 * right and a request's send-once right. A right or file no object took
	 * goes here.
	 */
	for (i = 0; i < ndesc; i++)
		desc[i].name = MACH_PORT_NULL;
	xo = nv2xpc(nv, &ports);
	nvlist_destroy(nv);
	for (i = 0; i < ports.xpt_count; i++)
		if ((ports.xpt_taken & (1ULL << i)) == 0 &&
		    MACH_PORT_VALID(ports.xpt_names[i]))
			(void)mach_port_deallocate(mach_task_self(),
			    ports.xpt_names[i]);
	for (i = 0; i < ports.xpt_fd_count; i++)
		if (ports.xpt_fds[i] >= 0)
			(void)close(ports.xpt_fds[i]);
	if (xo == NULL) {
		free(token);
		error = ENOMEM;
		goto invalid;
	}
	xo->xo_audit_token = token;
	xo->xo_flags |= _XPC_FROM_WIRE;
	if (sonce != MACH_PORT_NULL &&
	    request->msgh_id == XPC_PIPE_PEER_PORT_REQUEST_ID)
		xo->xo_flags |= _XPC_REPLY_PEER_PORT;
	xo->xo_seqid = id;
	/* No failure follows: the rights pass to the object or the caller. */
	if (own_reply)
		xo->xo_reply_port = request->msgh_remote_port;
	xo->xo_reply_once = sonce;
	*result = xo;
	*idp = id;
	return (0);
invalid_list:
	nvlist_destroy(nv);
invalid:
	if (reply != NULL) {
		reply->name = MACH_PORT_NULL;
		xpc_pipe_release_reply(sonce, id);
	}
	mach_msg_destroy(request);
	return (error);
}

/*
 * What libxpc says to the other side about conversation number, beside the
 * program's messages: a header and the number. A library that does not know the
 * ID finds the message too short for one of ours, destroys it, and goes on.
 */
struct xpc_note {
	mach_msg_header_t header;
	uint64_t	number;
};
_Static_assert(sizeof(struct xpc_note) < offsetof(struct xpc_message, data),
    "an older library refuses a note as too short");

/*
 * Send the note id to client, with a send right made from local when that is
 * not null. The caller keeps its rights. Without room on the client's port this
 * waits timeout milliseconds at most, or for as long as it takes with
 * XPC_PIPE_NOTE_WAIT. False: not sent.
 */
__private_extern__ bool
xpc_pipe_send_note(mach_port_t client, mach_msg_id_t id, mach_port_t local,
    uint64_t number, mach_msg_timeout_t timeout)
{
	struct xpc_note note;
	kern_return_t kr;

	memset(&note, 0, sizeof(note));
	note.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND,
	    local != MACH_PORT_NULL ? MACH_MSG_TYPE_MAKE_SEND : 0);
	note.header.msgh_size = sizeof(note);
	note.header.msgh_remote_port = client;
	note.header.msgh_local_port = local;
	note.header.msgh_id = id;
	note.number = number;
	kr = mach_msg(&note.header, MACH_SEND_MSG |
	    (timeout != XPC_PIPE_NOTE_WAIT ? MACH_SEND_TIMEOUT : 0),
	    sizeof(note), 0, MACH_PORT_NULL, timeout, MACH_PORT_NULL);
	if (kr == KERN_SUCCESS)
		return (true);
	/* The kernel gave it back: the rights in it are ours to release. */
	if ((kr & ~MACH_MSG_MASK) == MACH_SEND_TIMED_OUT ||
	    (kr & ~MACH_MSG_MASK) == MACH_SEND_INTERRUPTED)
		xpc_pipe_release_returned(&note.header, MACH_MSG_TYPE_COPY_SEND,
		    0, 0, NULL);
	return (false);
}

/*
 * Release the send-once right of a request that gets no answer, the request's
 * ID being id. Of a numbered request the requester is told that it was released
 * (XPC_PIPE_UNANSWERED_ID): so the kernel's own notice, which it gets when a
 * process ends with the right, says that. An older library's request, or a note
 * that could not go, leaves only the kernel's. A send to a send-once right does
 * not wait for room.
 */
__private_extern__ void
xpc_pipe_release_reply(mach_port_t sonce, uint64_t id)
{
	struct xpc_note note;
	kern_return_t kr;

	if (XPC_ID_CONVERSATION(id) != 0) {
		memset(&note, 0, sizeof(note));
		note.header.msgh_bits =
		    MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
		note.header.msgh_size = sizeof(note);
		note.header.msgh_remote_port = sonce;
		note.header.msgh_id = XPC_PIPE_UNANSWERED_ID;
		note.number = XPC_ID_CONVERSATION(id);
		kr = mach_msg_send(&note.header);
		if (kr == KERN_SUCCESS || !xpc_send_kept(kr))
			return;
	}
	(void)mach_port_deallocate(mach_task_self(), sonce);
}

/*
 * Whether message is the note id, and its number. Only the introduction carries
 * a right, a send right.
 */
static bool
xpc_pipe_is_note(const struct xpc_recv_message *message, mach_msg_id_t id,
    uint64_t *number)
{
	const struct xpc_note *note;

	note = (const void *)message;
	if (note->header.msgh_id != id ||
	    note->header.msgh_size != sizeof(*note) ||
	    (note->header.msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0)
		return (false);
	if (id == XPC_PIPE_PEER_HERE_ID ?
	    MACH_MSGH_BITS_REMOTE(note->header.msgh_bits) !=
	    MACH_MSG_TYPE_PORT_SEND : note->header.msgh_remote_port !=
	    MACH_PORT_NULL)
		return (false);
	*number = note->number;
	return (true);
}

/*
 * Whether message is the kernel's notification id, of size bytes. Anyone with a
 * right to the port can send its ID and size, so the trailer decides: the kernel
 * writes the sender's tokens there, its own for its own messages. No process has
 * its security token, nor an audit token of zeros, which would be pid 0's.
 */
static bool
xpc_pipe_is_notice(const struct xpc_recv_message *message, mach_msg_id_t id,
    mach_msg_size_t size)
{
	static const security_token_t security = KERNEL_SECURITY_TOKEN_VALUE;
	static const audit_token_t audit = KERNEL_AUDIT_TOKEN_VALUE;
	const mach_msg_audit_trailer_t *tr;

	if (message->header.msgh_id != id ||
	    (message->header.msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0 ||
	    message->header.msgh_size != size)
		return (false);
	tr = (const void *)((const char *)message + round_msg(size));
	return (tr->msgh_trailer_type == MACH_MSG_TRAILER_FORMAT_0 &&
	    tr->msgh_trailer_size >= sizeof(*tr) &&
	    memcmp(&tr->msgh_sender, &security, sizeof(security)) == 0 &&
	    memcmp(&tr->msgh_audit, &audit, sizeof(audit)) == 0);
}

static bool
xpc_pipe_no_senders(const struct xpc_recv_message *message, uint64_t *count)
{

	if (!xpc_pipe_is_notice(message, MACH_NOTIFY_NO_SENDERS,
	    offsetof(mach_no_senders_notification_t, trailer)))
		return (false);
	*count = ((const mach_no_senders_notification_t *)
	    (const void *)message)->not_count;
	return (true);
}

/*
 * One receive on local into buf, with the audit trailer, without waiting. The
 * kernel answers MACH_RCV_PORT_CHANGED when the port went into a port set or
 * out of one meanwhile, which dispatch's manager does for each event of a
 * source. Nothing was received and the port is as good as before: again.
 */
static kern_return_t
xpc_pipe_receive_into(mach_port_t local, mach_msg_header_t *buf,
    mach_msg_size_t capacity, mach_msg_option_t large)
{
	kern_return_t kr;

	do {
		buf->msgh_size = capacity;
		buf->msgh_local_port = local;
#ifdef XPC_CONSUMER_TESTING
		kr = op500_receive(buf,
#else
		kr = mach_msg(buf,
#endif
		    MACH_RCV_MSG | MACH_RCV_TIMEOUT | large |
		    MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
		    MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
		    0, capacity, local, 0, MACH_PORT_NULL);
	} while (kr == MACH_RCV_PORT_CHANGED);
	return (kr);
}

/*
 * Take the message at the head of local's queue off it, unread: a receive
 * without MACH_RCV_LARGE into a buffer it does not fit dequeues it, and the
 * kernel destroys every right and region it carries (msg_receive_error_bounded).
 */
static void
xpc_pipe_drop(mach_port_t local)
{
	struct {
		mach_msg_header_t header;
		mach_msg_audit_trailer_t trailer;
	} head;
	kern_return_t kr;

	memset(&head, 0, sizeof(head));
	kr = xpc_pipe_receive_into(local, &head.header, sizeof(head), 0);
	/* A message as small as a header fits; it goes here instead. */
	if (kr == KERN_SUCCESS || (kr & ~MACH_MSG_MASK) == MACH_RCV_BODY_ERROR)
		mach_msg_destroy(&head.header);
}

/*
 * The next message on local. A message the stack buffer does not hold stays
 * queued with MACH_RCV_LARGE, and the kernel writes its size, without the
 * trailer, into the header; up to XPC_MAX_MESSAGE it is read again into a
 * buffer of its own. One that is not read (over the cap, no memory for its
 * buffer, or too large again) is logged, taken off the queue once, and
 * returned as EMSGSIZE or ENOMEM: one message handled, none for the caller.
 * The kernel's no-senders notification is XPC_PIPE_NO_SENDERS and its send-once
 * notification XPC_PIPE_SEND_ONCE. Word that a conversation is over is
 * XPC_PIPE_PEER_GONE, a new peer's XPC_PIPE_PEER_HERE, and that a request was
 * released XPC_PIPE_UNANSWERED.
 */
int
xpc_pipe_receive(mach_port_t local, mach_port_t *remote, xpc_object_t *result,
    uint64_t *id)
{
	struct xpc_recv_message message = {0};
	struct xpc_recv_message *buf;
	mach_msg_header_t *request;
	mach_msg_size_t capacity, size;
	kern_return_t kr;
	int error;

	buf = &message;
	capacity = sizeof(message);
	kr = xpc_pipe_receive_into(local, &buf->header, capacity, MACH_RCV_LARGE);
	if (kr == MACH_RCV_TOO_LARGE) {
		size = message.header.msgh_size;
		if (size > XPC_MAX_MESSAGE) {
			os_log_error(xpc_pipe_log(),
			    "message of %u bytes on port %u not read: over the cap of %u bytes",
			    size, local, (unsigned)XPC_MAX_MESSAGE);
			xpc_pipe_drop(local);
			return (EMSGSIZE);
		}
		capacity = round_msg(size) + sizeof(mach_msg_audit_trailer_t);
		/* Not zeroed: the decoder reads only what its checks allow. */
		if ((buf = malloc(capacity)) == NULL) {
			os_log_error(xpc_pipe_log(),
			    "message of %u bytes on port %u not read: no memory for its buffer of %u bytes (cap %u bytes)",
			    size, local, capacity, (unsigned)XPC_MAX_MESSAGE);
			xpc_pipe_drop(local);
			return (ENOMEM);
		}
		kr = xpc_pipe_receive_into(local, &buf->header, capacity,
		    MACH_RCV_LARGE);
		if (kr == MACH_RCV_TOO_LARGE) {
			os_log_error(xpc_pipe_log(),
			    "message of %u bytes on port %u not read: larger than its buffer of %u bytes (cap %u bytes)",
			    buf->header.msgh_size, local, capacity,
			    (unsigned)XPC_MAX_MESSAGE);
			free(buf);
			xpc_pipe_drop(local);
			return (EMSGSIZE);
		}
	}
	request = &buf->header;
	if (kr != KERN_SUCCESS) {
		if ((kr & ~MACH_MSG_MASK) == MACH_RCV_BODY_ERROR)
			mach_msg_destroy(request);
		if (kr != MACH_RCV_TIMED_OUT)
			os_log_error(xpc_pipe_log(),
			    "receive on port %u returned %#x", local,
			    (unsigned)kr);
		if (buf != &message)
			free(buf);
		return (kr);
	}
	if (xpc_pipe_no_senders(buf, id))
		error = XPC_PIPE_NO_SENDERS;
	else if (xpc_pipe_is_notice(buf, MACH_NOTIFY_SEND_ONCE,
	    offsetof(mach_send_once_notification_t, trailer)))
		error = XPC_PIPE_SEND_ONCE;
	else if (xpc_pipe_is_note(buf, XPC_PIPE_PEER_GONE_ID, id))
		error = XPC_PIPE_PEER_GONE;
	else if (xpc_pipe_is_note(buf, XPC_PIPE_PEER_HERE_ID, id))
		error = XPC_PIPE_PEER_HERE;
	else if (xpc_pipe_is_note(buf, XPC_PIPE_UNANSWERED_ID, id))
		error = XPC_PIPE_UNANSWERED;
	else
		error = xpc_pipe_decode(buf, capacity, false, result, id);
	if (error == 0 || error == XPC_PIPE_PEER_HERE) {
		/* The caller owns this right; a request's send-once right is the object's. */
		*remote = request->msgh_remote_port;
	}
	if (buf != &message)
		free(buf);
	return (error);
}

int
xpc_pipe_try_receive(mach_port_t portset, xpc_object_t *requestobj, mach_port_t *rcvport,
	boolean_t (*demux)(mach_msg_header_t *, mach_msg_header_t *), mach_msg_size_t msgsize,
	int flags)
{
	struct xpc_recv_message message = {0};
	struct xpc_recv_message rsp_message = {0};
	mach_msg_header_t *request;
	kern_return_t kr;
	mach_msg_header_t *response;
	mach_msg_trailer_t *tr;
	int data_size;
	struct xpc_object *xo;
	audit_token_t *auditp;
	uint64_t id;
	xpc_u val;

	request = &message.header;
	response = &rsp_message.header;
	size_t capacity = msgsize == 0 ? sizeof(message) : MIN(msgsize, sizeof(message));
	/* should be size - but what about arbitrary XPC data? */
	request->msgh_size = capacity;
	request->msgh_local_port = portset;
#ifdef XPC_CONSUMER_TESTING
	kr = op500_receive(request, MACH_RCV_MSG |
#else
	kr = mach_msg(request, MACH_RCV_MSG |
#endif
	    MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
	    MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
	    0, request->msgh_size, request->msgh_local_port,
	    MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);

	if (kr != 0) {
		LOG("mach_msg_receive returned %d\n", kr);
		if ((kr & ~MACH_MSG_MASK) == MACH_RCV_BODY_ERROR)
			mach_msg_destroy(request);
		return (kr);
	}
	*rcvport = request->msgh_remote_port;
	if (demux(request, response)) {
		if (!(response->msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
		    ((mig_reply_error_t *)response)->RetCode != KERN_SUCCESS) {
			if (((mig_reply_error_t *)response)->RetCode == MIG_NO_REPLY)
				return (TRUE);
			/* Preserve the reply right for the generated error response. */
			request->msgh_remote_port = MACH_PORT_NULL;
			mach_msg_destroy(request);
		}
		if (response->msgh_remote_port == MACH_PORT_NULL) {
			if (response->msgh_bits & MACH_MSGH_BITS_COMPLEX)
				mach_msg_destroy(response);
			return (TRUE);
		}
		kr = mach_msg(response, MACH_SEND_MSG |
		    (MACH_MSGH_BITS_REMOTE(response->msgh_bits) ==
		    MACH_MSG_TYPE_MOVE_SEND_ONCE ? 0 : MACH_SEND_TIMEOUT),
		    response->msgh_size, 0, MACH_PORT_NULL, 0, MACH_PORT_NULL);
		switch (kr & ~MACH_MSG_MASK) {
		case MACH_SEND_INVALID_DEST:
		case MACH_SEND_TIMED_OUT:
		case MACH_SEND_INTERRUPTED:
			/* Unsent or pseudo-received: these resources are still ours. */
			mach_msg_destroy(response);
			break;
		case MACH_SEND_INVALID_HEADER:
		case MACH_SEND_INVALID_REPLY:
		case MACH_SEND_INVALID_NOTIFY:
		case MACH_SEND_INVALID_DATA:
			/* Header/copyin failures before any body resources are taken. */
			mach_msg_destroy(response);
			break;
		default:
			/* Success or body-copyin failure: do not release consumed data. */
			break;
		}
		return (TRUE);
	}
	if (flags & XPC_PIPE_RECEIVE_MIG_ONLY) {
		/* Every received OOL mapping belongs to us. The kernel preserves
		 * physical-copy's clear deallocate bit; destruction still needs
		 * to release its newly copied-out mapping. Do not change this bit
		 * on the legacy decode path or on outgoing MIG replies. */
		if ((request->msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
		    request->msgh_size >= sizeof(mach_msg_base_t) &&
		    request->msgh_size <= capacity) {
			mach_msg_body_t *body = (mach_msg_body_t *)(request + 1);
			char *cursor = (char *)(body + 1);
			char *end = (char *)request + request->msgh_size;
			for (mach_msg_size_t i = 0; i < body->msgh_descriptor_count; i++) {
				mach_msg_descriptor_t d;
				size_t length;
				if ((size_t)(end - cursor) < sizeof(d.type))
					break;
				memset(&d, 0, sizeof(d));
				memcpy(&d, cursor, sizeof(d.type));
				switch (d.type.type) {
				case MACH_MSG_PORT_DESCRIPTOR:
					length = sizeof(d.port);
					break;
				case MACH_MSG_OOL_DESCRIPTOR:
				case MACH_MSG_OOL_VOLATILE_DESCRIPTOR:
					length = sizeof(d.out_of_line);
					break;
				case MACH_MSG_OOL_PORTS_DESCRIPTOR:
					length = sizeof(d.ool_ports);
					break;
				default:
					goto raw_destroy;
				}
				if ((size_t)(end - cursor) < length)
					break;
				memcpy(&d, cursor, length);
				if (d.type.type == MACH_MSG_OOL_PORTS_DESCRIPTOR)
					d.ool_ports.deallocate = TRUE;
				else if (d.type.type != MACH_MSG_PORT_DESCRIPTOR)
					d.out_of_line.deallocate = TRUE;
				memcpy(cursor, &d, length);
				cursor += length;
			}
		}
raw_destroy:
		mach_msg_destroy(request);
		*requestobj = NULL;
		*rcvport = MACH_PORT_NULL;
		return (0);
	}
	return (xpc_pipe_decode(&message, capacity, true, requestobj, &id));
}

int
xpc_call_wakeup(mach_port_t rport, int retcode)
{
	mig_reply_error_t msg;
	int err;
	kern_return_t kr;

	msg.Head.msgh_remote_port = rport;
	msg.RetCode = retcode;
	kr = mach_msg_send(&msg.Head);
	if (kr != KERN_SUCCESS)
		err = (kr == KERN_INVALID_TASK) ? EPIPE : EINVAL;
	else
		err = 0;

	return (err);
}
