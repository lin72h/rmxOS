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

#ifndef	_LIBXPC_XPC_INTERNAL_H
#define	_LIBXPC_XPC_INTERNAL_H

#include "nv.h"
#include "nv_impl.h"
#include <pthread.h>

/* A trace on stderr, only in builds that define XPC_DEBUG. */
#ifdef XPC_DEBUG
#define debugf(...) 				\
    do { 					\
    	fprintf(stderr, "%s: ", __func__);	\
    	fprintf(stderr, __VA_ARGS__);		\
    	fprintf(stderr, "\n");			\
    } while(0);
#else
#define debugf(...)	do { } while (0)
#endif

#define _XPC_TYPE_INVALID		0
#define _XPC_TYPE_DICTIONARY		1
#define _XPC_TYPE_ARRAY			2
#define _XPC_TYPE_BOOL			3
#define _XPC_TYPE_CONNECTION		4
#define _XPC_TYPE_ENDPOINT		5
#define	_XPC_TYPE_NULL			6
#define _XPC_TYPE_INT64			8
#define _XPC_TYPE_UINT64		9
#define _XPC_TYPE_DATE			10
#define _XPC_TYPE_DATA			11
#define _XPC_TYPE_STRING		12
#define _XPC_TYPE_UUID			13
#define _XPC_TYPE_FD			14
#define _XPC_TYPE_SHMEM			15
#define _XPC_TYPE_ERROR			16
#define _XPC_TYPE_DOUBLE		17
#define _XPC_TYPE_MAX			_XPC_TYPE_DOUBLE

struct xpc_object;
struct xpc_dict_pair;

TAILQ_HEAD(xpc_dict_head, xpc_dict_pair);
TAILQ_HEAD(xpc_array_head, xpc_object);

typedef union {
	struct xpc_dict_head dict;
	struct xpc_array_head array;
	uint64_t ui;
	int64_t i;
	const char *str;
	bool b;
	double d;
	uintptr_t ptr;
	int fd;
	uuid_t uuid;
	mach_port_t port;
} xpc_u;	


#define _XPC_FROM_WIRE		0x1
#define _XPC_GLOBAL_OBJECT_FLAG	0x2
/* An endpoint from xpc_endpoint_create(): it holds a reference on xo_port. */
#define _XPC_OWNS_PORT		0x4
/*
 * A dictionary from xpc_dictionary_create_reply() that took its request's
 * send-once right: once that right is used, the reply is sent nowhere.
 */
#define _XPC_REPLY		0x8
/* The requester accepts the server peer's send right in the reply header. */
#define _XPC_REPLY_PEER_PORT	0x10

/* A pipe request that opts in to receiving the server peer's send right. */
#define XPC_PIPE_PEER_PORT_REQUEST_ID	0x58504301
/* A note to a client (xpc_pipe_send_note): this conversation is over. */
#define XPC_PIPE_PEER_GONE_ID		0x58504302
/* A note to a client: it has a peer, whose port the note's right is to. */
#define XPC_PIPE_PEER_HERE_ID		0x58504303
/*
 * A note on a request's send-once right (xpc_pipe_release_reply): the process
 * that has the request lives, and releases it unanswered.
 */
#define XPC_PIPE_UNANSWERED_ID		0x58504304

/*
 * A client's message has the number of its conversation as its ID, marked as
 * such, and the first one that goes to the kernel in a conversation says so.
 * An older client's IDs count its messages: no mark.
 */
#define XPC_ID_NUMBERED		(1ULL << 63)
#define XPC_ID_FIRST		(1ULL << 62)
/* The conversation an ID names, with the mark; 0 for an older library's ID. */
#define XPC_ID_CONVERSATION(id)	\
    (((id) & XPC_ID_NUMBERED) != 0 ? (id) & ~XPC_ID_FIRST : 0)

struct xpc_object {
	uint8_t			xo_xpc_type;
	uint16_t		xo_flags;
	volatile uint32_t	xo_refcnt;
	size_t			xo_size;
	xpc_u			xo_u;
	audit_token_t *		xo_audit_token;
	/*
	 * A received message owns the header's reply right until it goes, or
	 * until a listener's peer has a right of its own.
	 */
	mach_port_t		xo_reply_port;
	TAILQ_ENTRY(xpc_object) xo_link;
	/*
	 * Dictionaries only. A received request's send-once right to its
	 * sender's reply port, or the reply that took it. Moved and used with
	 * atomic_readandclear_32(); released unused, it tells the sender that
	 * no reply will come (xpc_pipe_release_reply). The global error objects
	 * (xpc_type.c) end before this field.
	 */
	volatile mach_port_t	xo_reply_once;
	/*
	 * Dictionaries only: the number of the message it came in, or of the
	 * request it answers; 0 for neither. No part of the value.
	 */
	uint64_t		xo_seqid;
};

struct xpc_dict_pair {
	const char *		key;
	struct xpc_object *	value;
	TAILQ_ENTRY(xpc_dict_pair) xo_link;
};

/*
 * The context of each call's reply port (mach_port_set_context): "xpc.rply".
 * Only a mark, so that a test can tell a reply port from the other receive
 * rights of its task, such as a thread's MIG reply port.
 */
#define XPC_REPLY_PORT_CONTEXT	0x7870632e72706c79ULL

/*
 * A request that expects a reply. Its reply port's receive right is the
 * call's own; the request carries a send-once right to it. The call is held
 * by its completion (whoever detaches it from xc_pending), by its reply
 * source until that source's cancel handler, and by the send of its request.
 * The last of the three releases the reply port and frees the call.
 */
struct xpc_pending_call {
	uint64_t		xp_id;
	xpc_object_t		xp_response;
	dispatch_queue_t	xp_queue;
	xpc_handler_t		xp_handler;
	struct xpc_connection *	xp_conn;	/* held by the reply source */
	dispatch_source_t	xp_reply_source;
	mach_port_t		xp_reply_port;
	volatile u_int		xp_refs;
	bool			xp_listed;	/* in xc_pending, under xc_pending_lock */
	struct xpc_connection *	xp_lost_conn;	/* held; it lost xp_lost, */
	uint64_t		xp_lost;	/* which completed this call */
	TAILQ_ENTRY(xpc_pending_call) xp_link;
	dispatch_group_t	xp_reply_group;
	dispatch_group_t	xp_all_replies;
};
TAILQ_HEAD(xpc_pending_head, xpc_pending_call);

struct xpc_connection {
	struct xpc_object	xc_object;
	const char *		xc_name;
	mach_port_t		xc_remote_port;
	mach_port_t		xc_local_port;
	xpc_handler_t		xc_handler;
	xpc_finalizer_t		xc_finalizer;
	dispatch_source_t	xc_recv_source;
	dispatch_queue_t	xc_send_queue;
	dispatch_queue_t	xc_recv_queue;
	dispatch_queue_t	xc_target_queue;
	dispatch_group_t	xc_reply_group;	/* under xc_pending_lock */
	dispatch_source_t	xc_send_source;
	dispatch_source_t	xc_peer_source;
	mach_port_t		xc_peer_port;	/* watch's uref, or MACH_PORT_DEAD */
	uint64_t		xc_peer_number;	/* the conversation it watches for */
	pthread_mutex_t		xc_remote_lock;
	pthread_mutex_t		xc_pending_lock;
	pthread_mutex_t		xc_lock;	/* handler, target queue and peer list */
	volatile u_int		xc_suspend_count;
	int			xc_transaction_count;
	int 			xc_flags;
	volatile u_int		xc_cancelled;
	volatile u_int		xc_started;
	volatile u_int		xc_sources_cancelled;
	volatile u_int		xc_source_cancel_count;
	volatile u_int		xc_sends_held;
	volatile uint64_t	xc_last_id;
	void *			xc_context;
	struct xpc_connection * xc_parent;
	bool			xc_owns_local_port;
	bool			xc_owns_remote_port;
	bool			xc_owns_local_send;	/* our uref on xc_local_port */
	bool			xc_mach_service;	/* attach at activation */
	bool			xc_listed;	/* in xc_parent's xc_peers */
	bool			xc_new;	/* the listener's handler has it; its xc_lock */
	bool			xc_listener;	/* hands each new remote out as a peer */
	bool			xc_from_endpoint;	/* remote taken from an endpoint */
	/*
	 * A client's conversations (xpc_connection_lost), under
	 * xc_pending_lock: the number of the current one, the last one that is
	 * over, the last one opened, the last one whose peer introduced itself
	 * (XPC_PIPE_PEER_HERE_ID), and the count of the first send right that
	 * was made to the client's port for the one last opened.
	 */
	uint64_t		xc_conversation;
	uint64_t		xc_over;
	uint64_t		xc_opened;
	uint64_t		xc_introduced;
	mach_port_mscount_t	xc_first_make;
	/*
	 * A listener's peer (xpc_connection_part): its client's number, with
	 * its mark, or 0, none; whether something with a right to the peer's
	 * port has reached the client; whether the peer has said its last.
	 * The last two change on its send queue alone.
	 */
	uint64_t		xc_client_number;
	bool			xc_told;
	bool			xc_parted;
	uid_t			xc_remote_euid;
	gid_t			xc_remote_guid;
	pid_t			xc_remote_pid;
	au_asid_t		xc_remote_asid;
	struct xpc_pending_head xc_pending;
	TAILQ_HEAD(, xpc_connection) xc_peers;
	TAILQ_ENTRY(xpc_connection) xc_link;
	dispatch_group_t	xc_interrupted_replies;	/* under xc_pending_lock */
	dispatch_group_t	xc_all_replies;		/* under xc_pending_lock */
};

struct xpc_service {
	mach_port_t		xs_remote_port;
	TAILQ_HEAD(, xpc_connection) xs_connections;
};

/*
 * The most endpoint values one message carries. Each goes as a port
 * descriptor with a send right (xpc_pipe_send_msg), after a request's
 * send-once reply right; a sender refuses a dictionary with more.
 */
#define XPC_MAX_ENDPOINTS	64

/*
 * The most file descriptor values one message carries, a cap of their own.
 * Each goes as a port descriptor that names the file, after the endpoints';
 * a sender refuses a dictionary with more.
 */
#define XPC_MAX_FDS		64

/*
 * A message's endpoints and files, each kind in walk order (xpc2nv,
 * nv2xpc). The packed list holds each endpoint as its index in xpt_names and
 * each file as its index in xpt_fds; the message's i-th endpoint descriptor
 * carries xpt_names[i] and its i-th file descriptor, after every endpoint's,
 * carries xpt_fds[i]. The sender counts every endpoint and every file, so
 * xpt_count over XPC_MAX_ENDPOINTS or xpt_fd_count over XPC_MAX_FDS refuses
 * the send; the receiver marks in xpt_taken each name an object took, and
 * sets to -1 each descriptor an object took.
 *
 * The sender alone: xpt_depth is the level xpc2nv is at, and xpt_refused, when
 * not empty, why this message cannot be sent.
 */
struct xpc_port_table {
	size_t		xpt_count;
	uint64_t	xpt_taken;
	mach_port_t	xpt_names[XPC_MAX_ENDPOINTS];
	size_t		xpt_fd_count;
	int		xpt_fds[XPC_MAX_FDS];
	int		xpt_depth;
	char		xpt_refused[96];
};
_Static_assert(XPC_MAX_ENDPOINTS <= 64, "xpt_taken has a bit per endpoint");
_Static_assert(XPC_MAX_FDS <= 64, "nv_slots_valid has a bit per file");

#define xo_nv xo_u.nv
#define xo_str xo_u.str
#define xo_bool xo_u.b
#define xo_uint xo_u.ui
#define xo_int xo_u.i
#define xo_ptr xo_u.ptr
#define xo_d xo_u.d
#define xo_fd xo_u.fd
#define xo_uuid xo_u.uuid
#define xo_port xo_u.port
#define xo_array xo_u.array
#define xo_dict xo_u.dict

__private_extern__ struct xpc_object *_xpc_prim_create(int type, xpc_u value,
    size_t size);
__private_extern__ struct xpc_object *_xpc_prim_create_flags(int type,
    xpc_u value, size_t size, uint16_t flags);
__private_extern__ const char *_xpc_get_type_name(xpc_object_t obj);
__private_extern__ struct xpc_object *nv2xpc(const nvlist_t *nv,
    struct xpc_port_table *ports);
__private_extern__ nvlist_t *xpc2nv(struct xpc_object *xo,
    struct xpc_port_table *ports);
__private_extern__ bool nv_slots_valid(const nvlist_t *nv, size_t count,
    struct xpc_port_table *ports);
__private_extern__ void xpc_object_destroy(struct xpc_object *xo);
__private_extern__ void xpc_connection_destroy(struct xpc_connection *conn);
__private_extern__ int xpc_pipe_send(xpc_object_t obj, mach_port_t dst,
    mach_port_t local, uint64_t id);
__private_extern__ int xpc_pipe_send_request(xpc_object_t obj, mach_port_t dst,
    mach_port_t local, uint64_t id, mach_port_t reply);
__private_extern__ int xpc_pipe_send_reply(xpc_object_t obj, mach_port_t sonce,
    mach_port_t local, uint64_t id, bool *kept);
/*
 * xpc_pipe_receive() read the kernel's MACH_NOTIFY_NO_SENDERS: no send right to
 * local is left, and *id is the count of those ever made. No errno value and
 * no Mach code.
 */
#define XPC_PIPE_NO_SENDERS	(-1)
/* It read an XPC_PIPE_PEER_GONE_ID note; *id is its number. */
#define XPC_PIPE_PEER_GONE	(-2)
/* It read an XPC_PIPE_PEER_HERE_ID note; *remote is the caller's as well. */
#define XPC_PIPE_PEER_HERE	(-3)
/* It read an XPC_PIPE_UNANSWERED_ID note. */
#define XPC_PIPE_UNANSWERED	(-4)
/* It read the kernel's MACH_NOTIFY_SEND_ONCE: a send-once right went unused. */
#define XPC_PIPE_SEND_ONCE	(-5)
/* xpc_pipe_send_note()'s timeout for a client that is sure to make room. */
#define XPC_PIPE_NOTE_WAIT	((mach_msg_timeout_t)-1)
__private_extern__ bool xpc_pipe_send_note(mach_port_t client,
    mach_msg_id_t id, mach_port_t local, uint64_t number,
    mach_msg_timeout_t timeout);
__private_extern__ void xpc_pipe_release_reply(mach_port_t sonce, uint64_t id);
__private_extern__ int xpc_pipe_receive(mach_port_t local, mach_port_t *remote,
    xpc_object_t *result, uint64_t *id);

void fail_log(const char *) __dead2;

#endif	/* _LIBXPC_XPC_INTERNAL_H */
