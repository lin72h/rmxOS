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

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <mach/mach.h>
#include <mach/notify.h>
#include <servers/bootstrap.h>
#include <bootstrap_priv.h>
#include <launch.h>
#include <vproc.h>
#include <vproc_priv.h>
#include <xpc/xpc.h>
#include <machine/atomic.h>
#include <Block.h>
#include "xpc_internal.h"
#ifdef XPC_CONSUMER_TESTING
#include "../../tests/lib/libxpc/projection.h"
#endif

#define XPC_CONNECTION_NEXT_ID(conn) (atomic_fetchadd_64(&conn->xc_last_id, 1))

#define XPC_CONVERSATION_ID(number)	((number) | XPC_ID_NUMBERED)

struct xpc_send_context {
	struct xpc_connection *xsc_connection;
	xpc_object_t		xsc_message;
	uint64_t		xsc_id;
	struct xpc_pending_call *xsc_call;	/* a request's call, held */
};

/* The event's dictionary owns the header right it came with (xo_reply_port). */
struct xpc_event_context {
	struct xpc_connection *xec_connection;
	xpc_object_t		xec_event;
	uint64_t		xec_lost;	/* the conversation this ends, or 0 */
};

static void xpc_connection_recv_message(void *context);
static bool xpc_connection_arm_reply(struct xpc_connection *conn,
    struct xpc_pending_call *call);
static void xpc_connection_reply_event(void *context);
static bool xpc_connection_handle_reply(struct xpc_pending_call *call,
    bool take);
static void xpc_connection_drop_call(struct xpc_connection *conn,
    struct xpc_pending_call *call);
static void xpc_connection_drain_replies(struct xpc_connection *conn,
    uint64_t lost);
static bool xpc_connection_introduced(struct xpc_connection *conn,
    uint64_t number);
static void xpc_connection_reply_cancelled(void *context);
static bool xpc_connection_claim(struct xpc_connection *conn,
    struct xpc_pending_call *call);
static void xpc_pending_release(struct xpc_pending_call *call);
static xpc_object_t xpc_connection_drop_error(struct xpc_connection *conn);
static void xpc_connection_set_credentials(struct xpc_connection *conn,
    audit_token_t *tok);
static void xpc_connection_remote_dead(void *context);
static void xpc_connection_arm_peer_source(struct xpc_connection *conn,
    mach_port_t port, uint64_t id);
static void xpc_connection_retire_peer_source(struct xpc_connection *conn);
static bool xpc_connection_cancel_sources(struct xpc_connection *conn);
static void xpc_connection_dispatch_event(struct xpc_connection *conn,
    xpc_object_t event, dispatch_group_t replies, uint64_t lost);
static void xpc_connection_invoke_event(void *context);
static void xpc_connection_invoke_pending(void *context);
static void xpc_connection_dispatch_pending(struct xpc_connection *conn,
    struct xpc_pending_call *call);
static void xpc_connection_arm_send_source(struct xpc_connection *conn);
static bool xpc_connection_can_reconnect(struct xpc_connection *conn);
static bool xpc_connection_is_client(struct xpc_connection *conn);
static bool xpc_connection_open(struct xpc_connection *conn, uint64_t number);
static void xpc_connection_lost(struct xpc_connection *conn, uint64_t number);
static void xpc_connection_learned(struct xpc_connection *conn,
    uint64_t number);
static void xpc_connection_take(struct xpc_connection *conn);
static bool xpc_connection_receive_one(struct xpc_connection *conn);
static bool xpc_connection_report_cancel(struct xpc_connection *conn);
static void xpc_connection_resume_all(struct xpc_connection *conn);
static void xpc_connection_send_work(void *context);
static void xpc_connection_source_cancelled(void *context);
static bool xpc_connection_attach(struct xpc_connection *conn);
static void xpc_connection_release_sends(struct xpc_connection *conn);
static void xpc_connection_release_rights(struct xpc_connection *conn);
static void xpc_connection_release_local(mach_port_t port, bool send);
static void xpc_connection_part(void *context);
static void xpc_connection_unlist(struct xpc_connection *conn);
static void xpc_connection_cancel_peers(struct xpc_connection *conn);
static dispatch_queue_t xpc_connection_reply_queue(struct xpc_connection *conn);
static bool xpc_send(xpc_connection_t xconn, xpc_object_t message, uint64_t id,
    struct xpc_pending_call *call);
static struct xpc_connection *xpc_connection_alloc(const char *name,
    dispatch_queue_t targetq);
static bool xpc_port_add_ref(mach_port_t name);
static bool xpc_connection_remote_alive(struct xpc_connection *conn);

/*
 * connection.h: "If NULL, an anonymous listener connection will be created."
 * libxpc's own unnamed connections (a client from an endpoint, a listener's
 * peer) come from xpc_connection_alloc() and are not listeners.
 */
xpc_connection_t
xpc_connection_create(const char *name, dispatch_queue_t targetq)
{
	struct xpc_connection *conn;

	conn = xpc_connection_alloc(name, targetq);
	if (conn != NULL && name == NULL)
		conn->xc_listener = true;
	return (conn);
}

static struct xpc_connection *
xpc_connection_alloc(const char *name, dispatch_queue_t targetq)
{
	int error;
	kern_return_t kr;
	char *qname = NULL;
	struct xpc_connection *conn;

	if ((conn = malloc(sizeof(struct xpc_connection))) == NULL) {
		errno = ENOMEM;
		return (NULL);
	}

	memset(conn, 0, sizeof(struct xpc_connection));
	if (pthread_mutex_init(&conn->xc_remote_lock, NULL) != 0) {
		free(conn);
		errno = ENOMEM;
		return (NULL);
	}
	if (pthread_mutex_init(&conn->xc_pending_lock, NULL) != 0) {
		pthread_mutex_destroy(&conn->xc_remote_lock);
		free(conn);
		errno = ENOMEM;
		return (NULL);
	}
	if (pthread_mutex_init(&conn->xc_lock, NULL) != 0) {
		pthread_mutex_destroy(&conn->xc_pending_lock);
		pthread_mutex_destroy(&conn->xc_remote_lock);
		free(conn);
		errno = ENOMEM;
		return (NULL);
	}
	conn->xc_object.xo_xpc_type = _XPC_TYPE_CONNECTION;
	conn->xc_object.xo_refcnt = 1;
	conn->xc_object.xo_size = sizeof(*conn);
	conn->xc_last_id = 1;
	conn->xc_conversation = 1;
	TAILQ_INIT(&conn->xc_peers);
	TAILQ_INIT(&conn->xc_pending);
	if (name != NULL) {
		conn->xc_name = strdup(name);
		if (conn->xc_name == NULL)
			goto nomem;
	}

	/* Create send queue */
	if (asprintf(&qname, "com.ixsystems.xpc.connection.sendq.%p", conn) < 0)
		goto nomem;
	conn->xc_send_queue = dispatch_queue_create(qname, NULL);
	free(qname);
	qname = NULL;
	if (conn->xc_send_queue == NULL)
		goto nomem;
	/* Sends wait for activation. */
	dispatch_suspend(conn->xc_send_queue);
	conn->xc_sends_held = 1;

	/* Create recv queue */
	if (asprintf(&qname, "com.ixsystems.xpc.connection.recvq.%p", conn) < 0)
		goto nomem;
	conn->xc_recv_queue = dispatch_queue_create(qname, NULL);
	free(qname);
	qname = NULL;
	if (conn->xc_recv_queue == NULL)
		goto nomem;

	/* Target queue; NULL is DISPATCH_TARGET_QUEUE_DEFAULT. */
	conn->xc_target_queue = targetq;
	if (targetq != NULL)
		dispatch_retain(targetq);
	dispatch_set_target_queue(conn->xc_recv_queue, targetq);

	/* Receive queue is initially suspended */
	dispatch_suspend(conn->xc_recv_queue);
	conn->xc_suspend_count = 1;

	/* Create local port */
	kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE,
	    &conn->xc_local_port);
	if (kr != KERN_SUCCESS) {
		error = EPERM;
		goto fail;
	}
	conn->xc_owns_local_port = true;

	kr = mach_port_insert_right(mach_task_self(), conn->xc_local_port,
	    conn->xc_local_port, MACH_MSG_TYPE_MAKE_SEND);
	if (kr != KERN_SUCCESS) {
		error = EPERM;
		goto fail;
	}
	conn->xc_owns_local_send = true;

	return (conn);

nomem:
	error = ENOMEM;
fail:
	free(qname);
	xpc_release(conn);
	errno = error;
	return (NULL);
}

xpc_connection_t
xpc_connection_create_mach_service(const char *name, dispatch_queue_t targetq,
    uint64_t flags)
{
	struct xpc_connection *conn;

	conn = xpc_connection_alloc(name, targetq);
	if (conn == NULL)
		return (NULL);

	conn->xc_flags = flags;
	conn->xc_listener = (flags & XPC_CONNECTION_MACH_SERVICE_LISTENER) != 0;

	if (!(flags & XPC_CONNECTION_MACH_SERVICE_LISTENER) &&
	    !strcmp(name, "bootstrap")) {
		conn->xc_remote_port = bootstrap_port;
		return (conn);
	}

	/* A listener checks in, a client looks up, when activated. */
	conn->xc_mach_service = true;
	return (conn);
}

static bool
xpc_connection_attach(struct xpc_connection *conn)
{
	kern_return_t kr;
	mach_port_t port;

	/* Once its listener is gone, a connection from an endpoint is invalid. */
	if (conn->xc_from_endpoint)
		return (xpc_connection_remote_alive(conn));
	if (!conn->xc_mach_service)
		return (true);

	if (conn->xc_flags & XPC_CONNECTION_MACH_SERVICE_LISTENER) {
		if (conn->xc_owns_local_port) {
			xpc_connection_release_local(conn->xc_local_port,
			    conn->xc_owns_local_send);
			conn->xc_local_port = MACH_PORT_NULL;
			conn->xc_owns_local_port = false;
			conn->xc_owns_local_send = false;
		}
		/*
		 * The name has to be declared by this process's launchd job;
		 * a plain check-in would make launchd create it.
		 */
		kr = bootstrap_check_in2(bootstrap_port,
		    __DECONST(char *, conn->xc_name), &port,
		    BOOTSTRAP_STRICT_CHECKIN);
		if (kr != KERN_SUCCESS)
			return (false);
		conn->xc_local_port = port;
		conn->xc_owns_local_port = true;
		return (true);
	}

	/* Look up named mach service */
#ifdef XPC_CONSUMER_TESTING
	kr = op502_lookup(bootstrap_port, conn->xc_name, &port);
#else
	kr = bootstrap_look_up(bootstrap_port, conn->xc_name, &port);
#endif
	if (kr != KERN_SUCCESS)
		return (false);
	pthread_mutex_lock(&conn->xc_remote_lock);
	conn->xc_remote_port = port;
	conn->xc_owns_remote_port = true;
	pthread_mutex_unlock(&conn->xc_remote_lock);
	return (true);
}

xpc_connection_t
xpc_connection_create_from_endpoint(xpc_endpoint_t endpoint)
{
	struct xpc_connection *conn;
	struct xpc_object *xo;

	xo = endpoint;
	if (xo == NULL || xo->xo_xpc_type != _XPC_TYPE_ENDPOINT)
		return (NULL);

	conn = xpc_connection_alloc(NULL, NULL);
	if (conn == NULL)
		return (NULL);

	/*
	 * The connection takes its own reference on the endpoint's name: a send
	 * right, or a dead name once the listener is gone. Without one, or with
	 * a dead name, activation reports XPC_ERROR_CONNECTION_INVALID.
	 * Cancellation or the peer's death releases it (drop_rights).
	 */
	conn->xc_from_endpoint = true;
	if (xpc_port_add_ref(xo->xo_port)) {
		conn->xc_remote_port = xo->xo_port;
		conn->xc_owns_remote_port = true;
	}
	return (conn);
}

/*
 * Take one more user reference on name for a new holder: a send right (made
 * from the receive right when the task holds no send right), or a dead-name
 * reference once the port has died. False when name denotes neither; then
 * nothing was taken.
 */
static bool
xpc_port_add_ref(mach_port_t name)
{
	mach_port_type_t type;
	kern_return_t kr;
	int tries;

	if (!MACH_PORT_VALID(name))
		return (false);
	/* A port that dies between the two calls is read again as a dead name. */
	for (tries = 0; tries < 2; tries++) {
		if (mach_port_type(mach_task_self(), name, &type) != KERN_SUCCESS)
			return (false);
		if (type & MACH_PORT_TYPE_SEND)
			kr = mach_port_mod_refs(mach_task_self(), name,
			    MACH_PORT_RIGHT_SEND, 1);
		else if (type & MACH_PORT_TYPE_RECEIVE)
			kr = mach_port_insert_right(mach_task_self(), name, name,
			    MACH_MSG_TYPE_MAKE_SEND);
		else if (type & MACH_PORT_TYPE_DEAD_NAME)
			kr = mach_port_mod_refs(mach_task_self(), name,
			    MACH_PORT_RIGHT_DEAD_NAME, 1);
		else
			return (false);
		if (kr == KERN_SUCCESS)
			return (true);
	}
	return (false);
}

/* The remote is a live send right: not null, not a dead name. */
static bool
xpc_connection_remote_alive(struct xpc_connection *conn)
{
	mach_port_type_t type;
	bool alive;

	pthread_mutex_lock(&conn->xc_remote_lock);
	alive = conn->xc_remote_port != MACH_PORT_NULL &&
	    mach_port_type(mach_task_self(), conn->xc_remote_port, &type) ==
	    KERN_SUCCESS && (type & MACH_PORT_TYPE_SEND) != 0;
	pthread_mutex_unlock(&conn->xc_remote_lock);
	return (alive);
}

void
xpc_connection_set_target_queue(xpc_connection_t xconn,
    dispatch_queue_t targetq)
{
	struct xpc_connection *conn;
	dispatch_queue_t oldq;

	debugf("connection=%p", xconn);
	conn = xconn;
	/* NULL is DISPATCH_TARGET_QUEUE_DEFAULT. */
	if (targetq != NULL)
		dispatch_retain(targetq);
	pthread_mutex_lock(&conn->xc_lock);
	oldq = conn->xc_target_queue;
	conn->xc_target_queue = targetq;
	dispatch_set_target_queue(conn->xc_recv_queue, targetq);
	pthread_mutex_unlock(&conn->xc_lock);
	if (oldq != NULL)
		dispatch_release(oldq);
}

void
xpc_connection_set_event_handler(xpc_connection_t xconn,
    xpc_handler_t handler)
{
	struct xpc_connection *conn;
	xpc_handler_t old;

	debugf("connection=%p", xconn);
	conn = xconn;
	handler = (xpc_handler_t)Block_copy(handler);
	/* Each delivery reads the handler when it is invoked. */
	pthread_mutex_lock(&conn->xc_lock);
	old = conn->xc_handler;
	conn->xc_handler = handler;
	pthread_mutex_unlock(&conn->xc_lock);
	if (old != NULL)
		Block_release(old);
}

void
xpc_connection_suspend(xpc_connection_t xconn)
{
	struct xpc_connection *conn;

	conn = xconn;
	if (atomic_load_acq_int(&conn->xc_cancelled))
		return;
	atomic_add_int(&conn->xc_suspend_count, 1);
	dispatch_suspend(conn->xc_recv_queue);
}

void
xpc_connection_activate(xpc_connection_t xconn)
{
	struct xpc_connection *conn;
	u_int count;

	debugf("connection=%p", xconn);
	conn = xconn;
	if (!atomic_cmpset_int(&conn->xc_started, 0, 1))
		return;
	if (atomic_load_acq_int(&conn->xc_cancelled))
		return;
	if (!xpc_connection_attach(conn)) {
		/* One INVALID to the handler and every queued reply. */
		xpc_connection_cancel(conn);
		return;
	}

	if (xpc_connection_is_client(conn)) {
		/* From here only its messages make rights to its port. */
		pthread_mutex_lock(&conn->xc_remote_lock);
		if (conn->xc_owns_local_send) {
			(void)mach_port_deallocate(mach_task_self(),
			    conn->xc_local_port);
			conn->xc_owns_local_send = false;
		}
		pthread_mutex_unlock(&conn->xc_remote_lock);
	}

	/* Peers receive through their listener's source. */
	if (conn->xc_parent == NULL) {
		conn->xc_recv_source = dispatch_source_create(
		    DISPATCH_SOURCE_TYPE_MACH_RECV, conn->xc_local_port, 0,
		    conn->xc_recv_queue);
		if (conn->xc_recv_source != NULL) {
			dispatch_set_context(conn->xc_recv_source, conn);
			dispatch_source_set_event_handler_f(conn->xc_recv_source,
			    xpc_connection_recv_message);
			dispatch_resume(conn->xc_recv_source);
		}
	}

	xpc_connection_arm_send_source(conn);
	xpc_connection_release_sends(conn);

	/* Drop the inactive suspension, unless cancellation already did. */
	for (;;) {
		count = atomic_load_acq_int(&conn->xc_suspend_count);
		if (count == 0)
			return;
		if (atomic_cmpset_int(&conn->xc_suspend_count, count, count - 1))
			break;
	}
	dispatch_resume(conn->xc_recv_queue);
}

void
xpc_connection_resume(xpc_connection_t xconn)
{
	struct xpc_connection *conn;
	u_int count, floor;

	debugf("connection=%p", xconn);
	conn = xconn;
	if (atomic_load_acq_int(&conn->xc_cancelled))
		return;
	floor = 0;
	if (atomic_load_acq_int(&conn->xc_started) == 0) {
		/* Resuming an inactive connection not otherwise suspended activates it. */
		if (atomic_load_acq_int(&conn->xc_suspend_count) <= 1) {
			xpc_connection_activate(conn);
			return;
		}
		floor = 1;
	}
	for (;;) {
		count = atomic_load_acq_int(&conn->xc_suspend_count);
		if (count <= floor)
			return;
		if (atomic_cmpset_int(&conn->xc_suspend_count, count, count - 1))
			break;
	}

	dispatch_resume(conn->xc_recv_queue);
}

/*
 * The ID of a message the program sends now. A client's has the conversation
 * that is current at this call, not when the message's turn comes; a peer's
 * the one it was made for. A reply keeps its request's, and nothing else has
 * the ID of a dictionary that was received. Caller holds xc_pending_lock.
 */
static uint64_t
xpc_connection_message_id(struct xpc_connection *conn, xpc_object_t message,
    bool request)
{
	struct xpc_object *xo;
	uint64_t id;
	bool reply;

	xo = message;
	id = request || xo->xo_xpc_type != _XPC_TYPE_DICTIONARY ? 0 :
	    xo->xo_seqid;
	reply = !request && (xo->xo_flags & _XPC_REPLY) != 0;
	if (!reply && xpc_connection_is_client(conn))
		return (XPC_CONVERSATION_ID(conn->xc_conversation));
	if (!reply && conn->xc_client_number != 0)
		return (conn->xc_client_number);
	return (id != 0 ? id : XPC_CONNECTION_NEXT_ID(conn));
}

void
xpc_connection_send_message(xpc_connection_t xconn,
    xpc_object_t message)
{
	struct xpc_connection *conn;
	struct xpc_send_context *send;

	conn = xconn;
	if (atomic_load_acq_int(&conn->xc_cancelled))
		return;
	send = malloc(sizeof(*send));
	if (send == NULL)
		return;
	send->xsc_connection = xpc_retain(conn);
	send->xsc_message = xpc_retain(message);
	send->xsc_call = NULL;
	pthread_mutex_lock(&conn->xc_pending_lock);
	send->xsc_id = xpc_connection_message_id(conn, message, false);
	pthread_mutex_unlock(&conn->xc_pending_lock);
	dispatch_async_f(conn->xc_send_queue, send, xpc_connection_send_work);
}

void
xpc_connection_send_message_with_reply(xpc_connection_t xconn,
    xpc_object_t message, dispatch_queue_t targetq, xpc_handler_t handler)
{
	struct xpc_connection *conn;
	struct xpc_pending_call *call;
	struct xpc_send_context *send;

	conn = xconn;
	call = calloc(1, sizeof(*call));
	send = malloc(sizeof(*send));
#ifdef XPC_CONSUMER_TESTING
	if (op736_pending_alloc_fail()) {
		free(call);
		call = NULL;
	}
#endif
	if (call != NULL && send != NULL) {
		/* The completion's reference; the reply source takes another. */
		call->xp_refs = 1;
		if (!xpc_connection_arm_reply(conn, call)) {
			free(call);
			call = NULL;
		}
	}
	if (call == NULL || send == NULL) {
		free(call);
		free(send);
		/* Dispatch copies the handler; the completion owns its queue reference. */
		dispatch_queue_t queue = targetq ? targetq :
		    xpc_connection_reply_queue(conn);
		if (targetq != NULL)
			dispatch_retain(queue);
		dispatch_async(queue, ^{
			handler(XPC_ERROR_CONNECTION_INVALID);
			dispatch_release(queue);
		});
		return;
	}
	call->xp_handler = (xpc_handler_t)Block_copy(handler);
	call->xp_queue = targetq;
	if (call->xp_queue != NULL)
		dispatch_retain(call->xp_queue);
	send->xsc_connection = xpc_retain(conn);
	send->xsc_message = xpc_retain(message);
	send->xsc_call = call;
	pthread_mutex_lock(&conn->xc_pending_lock);
	if (atomic_load_acq_int(&conn->xc_cancelled)) {
		pthread_mutex_unlock(&conn->xc_pending_lock);
		xpc_release(send->xsc_message);
		xpc_release(send->xsc_connection);
		free(send);
		dispatch_source_cancel(call->xp_reply_source);
		call->xp_response = xpc_retain(XPC_ERROR_CONNECTION_INVALID);
		xpc_connection_dispatch_pending(conn, call);
		return;
	}
	/* The send's reference: the request names the reply port until sent. */
	atomic_add_int(&call->xp_refs, 1);
	call->xp_id = send->xsc_id =
	    xpc_connection_message_id(conn, message, true);
	call->xp_listed = true;
	TAILQ_INSERT_TAIL(&conn->xc_pending, call, xp_link);
	pthread_mutex_unlock(&conn->xc_pending_lock);
	dispatch_async_f(conn->xc_send_queue, send, xpc_connection_send_work);
}

xpc_object_t
xpc_connection_send_message_with_reply_sync(xpc_connection_t conn,
    xpc_object_t message)
{
	__block xpc_object_t result = NULL;
	dispatch_semaphore_t sem = dispatch_semaphore_create(0);

	/* The connection's receive queue may be suspended, including at cancel. */
	xpc_connection_send_message_with_reply(conn, message,
	    dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
	    ^(xpc_object_t o) {
		result = xpc_retain(o);
		dispatch_semaphore_signal(sem);
	});

	dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
	dispatch_release(sem);
	return (result);
}

void
xpc_connection_send_barrier(xpc_connection_t xconn, dispatch_block_t barrier)
{
	struct xpc_connection *conn;

	/*
	 * Behind every earlier send the send queue suspends itself, so no later
	 * send starts, and the block goes to the target queue; its return
	 * resumes the send queue. No thread waits. The connection, and with it
	 * the send queue, is held until then.
	 */
	conn = xpc_retain(xconn);
	dispatch_async(conn->xc_send_queue, ^{
		dispatch_queue_t queue;

		dispatch_suspend(conn->xc_send_queue);
		queue = xpc_connection_reply_queue(conn);
		dispatch_async(queue, ^{
			barrier();
			dispatch_resume(conn->xc_send_queue);
			xpc_release(conn);
			dispatch_release(queue);
		});
	});
}

void
xpc_connection_cancel(xpc_connection_t connection)
{
	struct xpc_connection *conn;

	conn = connection;
	if (!xpc_connection_report_cancel(conn))
		return;
	if (conn->xc_parent != NULL)
		dispatch_async_f(conn->xc_send_queue, xpc_retain(conn),
		    xpc_connection_part);
	xpc_connection_release_sends(conn);
	if (conn->xc_listener)
		xpc_connection_cancel_peers(conn);
	/* The rights go now, or when the last source has detached from them. */
	if (!xpc_connection_cancel_sources(conn))
		xpc_connection_release_rights(conn);
}

const char *
xpc_connection_get_name(xpc_connection_t connection)
{
	struct xpc_connection *conn;

	conn = connection;
	return (conn->xc_name);
}

uid_t
xpc_connection_get_euid(xpc_connection_t xconn)
{
	struct xpc_connection *conn;

	conn = xconn;
	return (conn->xc_remote_euid);
}

gid_t
xpc_connection_get_guid(xpc_connection_t xconn)
{
	struct xpc_connection *conn;

	conn = xconn;
	return (conn->xc_remote_guid);
}

gid_t
xpc_connection_get_egid(xpc_connection_t xconn)
{

	return (xpc_connection_get_guid(xconn));
}

/*
 * What a peer must be signed as. rmxOS has no code signing to check, so each
 * of these refuses and leaves the connection as it was: the caller must not
 * take the peer for a checked one.
 */
int
xpc_connection_set_peer_code_signing_requirement(xpc_connection_t xconn __unused,
    const char *requirement __unused)
{

	return (ENOTSUP);
}

int
xpc_connection_set_peer_entitlement_exists_requirement(xpc_connection_t xconn __unused,
    const char *entitlement __unused)
{

	return (ENOTSUP);
}

int
xpc_connection_set_peer_entitlement_matches_value_requirement(xpc_connection_t xconn __unused,
    const char *entitlement __unused, xpc_object_t value __unused)
{

	return (ENOTSUP);
}

int
xpc_connection_set_peer_team_identity_requirement(xpc_connection_t xconn __unused,
    const char *signing_identifier __unused)
{

	return (ENOTSUP);
}

int
xpc_connection_set_peer_platform_identity_requirement(xpc_connection_t xconn __unused,
    const char *signing_identifier __unused)
{

	return (ENOTSUP);
}

int
xpc_connection_set_peer_lightweight_code_requirement(xpc_connection_t xconn __unused,
    xpc_object_t requirement __unused)
{

	return (ENOTSUP);
}

pid_t
xpc_connection_get_pid(xpc_connection_t xconn)
{
	struct xpc_connection *conn;

	conn = xconn;
	return (conn->xc_remote_pid);
}

au_asid_t
xpc_connection_get_asid(xpc_connection_t xconn)
{
	struct xpc_connection *conn;

	conn = xconn;
	return (conn->xc_remote_asid);
}

void
xpc_connection_set_context(xpc_connection_t xconn, void *ctx)
{
	struct xpc_connection *conn;

	conn = xconn;
	conn->xc_context = ctx;
}

void *
xpc_connection_get_context(xpc_connection_t xconn)
{
	struct xpc_connection *conn;

	conn = xconn;
	return (conn->xc_context);
}

void
xpc_connection_set_finalizer_f(xpc_connection_t connection,
    xpc_finalizer_t finalizer)
{
	struct xpc_connection *conn;

	conn = connection;
	conn->xc_finalizer = finalizer;
}

xpc_endpoint_t
xpc_endpoint_create(xpc_connection_t connection)
{
	struct xpc_connection *conn;
	struct xpc_object *xo;
	xpc_u val;

	conn = connection;
	if (conn == NULL)
		return (NULL);

	memset(&val, 0, sizeof(val));	/* xo_port starts as MACH_PORT_NULL */
	xo = _xpc_prim_create_flags(_XPC_TYPE_ENDPOINT, val, 0, _XPC_OWNS_PORT);
	if (xo == NULL)
		return (NULL);
	/*
	 * The endpoint holds its own send right to the connection's port until
	 * its last reference goes (xpc_object_destroy). drop_rights releases the
	 * port under xc_remote_lock, so the right is taken while it is held.
	 */
	pthread_mutex_lock(&conn->xc_remote_lock);
	if (conn->xc_owns_local_port && xpc_port_add_ref(conn->xc_local_port))
		xo->xo_port = conn->xc_local_port;
	pthread_mutex_unlock(&conn->xc_remote_lock);
	return (xo);
}

/* xpc_main() has no caller to report to: say why on one line, and stop. */
static __dead2 __printflike(1, 2) void
xpc_main_refuse(const char *fmt, ...)
{
	char why[128];
	va_list ap;

	va_start(ap, fmt);
	(void)vsnprintf(why, sizeof(why), fmt, ap);
	va_end(ap);
	(void)fprintf(stderr, "%s: xpc_main: %s\n", getprogname(), why);
	abort();
}

struct xpc_main_service {
	const char *	xms_name;	/* the answer's own string */
	mach_port_t	xms_port;
};

static void
xpc_main_take(launch_data_t value, const char *name, void *context)
{
	struct xpc_main_service *service;

	service = context;
	service->xms_name = name;
	if (launch_data_get_type(value) == LAUNCH_DATA_MACHPORT)
		service->xms_port = launch_data_get_machport(value);
}

/*
 * Serve the one name of this process's launchd job. launchd says which it is
 * in its answer to a check-in, and launch_msg() has checked the name in by the
 * time it returns: the receive right is in that answer, and a listener that
 * checked in again would be refused.
 */
void
xpc_main(xpc_connection_handler_t handler)
{
	struct xpc_main_service service;
	struct xpc_connection *conn;
	launch_data_t request, job, services;
	int64_t managed;
	size_t count;

	/* launchd answers any process: one it did not start has a job too. */
	managed = 0;
	if (vproc_swap_integer(NULL, VPROC_GSK_IS_MANAGED, NULL,
	    &managed) != NULL || managed == 0)
		xpc_main_refuse("this process is not a launchd job");
	request = launch_data_new_string(LAUNCH_KEY_CHECKIN);
	job = request != NULL ? launch_msg(request) : NULL;
	if (job == NULL || launch_data_get_type(job) != LAUNCH_DATA_DICTIONARY)
		xpc_main_refuse("launchd refused the job's check-in");
	services = launch_data_dict_lookup(job, LAUNCH_JOBKEY_MACHSERVICES);
	count = services != NULL &&
	    launch_data_get_type(services) == LAUNCH_DATA_DICTIONARY ?
	    launch_data_dict_get_count(services) : 0;
	if (count != 1)
		xpc_main_refuse("the launchd job lists %zu names under "
		    LAUNCH_JOBKEY_MACHSERVICES ", not one", count);
	service.xms_name = NULL;
	service.xms_port = MACH_PORT_NULL;
	launch_data_dict_iterate(services, xpc_main_take, &service);
	if (service.xms_name == NULL || !MACH_PORT_VALID(service.xms_port))
		xpc_main_refuse("launchd refused the check-in of the job's name");

	conn = xpc_connection_alloc(service.xms_name, NULL);
	if (conn == NULL)
		xpc_main_refuse("no listener: %s", strerror(errno));
	launch_data_free(job);
	launch_data_free(request);
	/* The service's port in place of the one the connection made. */
	xpc_connection_release_local(conn->xc_local_port,
	    conn->xc_owns_local_send);
	conn->xc_local_port = service.xms_port;
	conn->xc_owns_local_send = false;
	conn->xc_flags = XPC_CONNECTION_MACH_SERVICE_LISTENER;
	conn->xc_listener = true;
	xpc_connection_set_event_handler(conn, ^(xpc_object_t event) {
		if (xpc_get_type(event) == XPC_TYPE_CONNECTION)
			handler((xpc_connection_t)event);
	});
	xpc_connection_activate(conn);
	dispatch_main();
}

void
xpc_transaction_begin(void)
{

}

void
xpc_transaction_end(void)
{

}

/*
 * Send one message on conn. True only when the kernel took it; the send-once
 * right to the reply port of call, a request's, went with it then. A client's
 * message whose conversation is over is not sent.
 */
static bool
xpc_send(xpc_connection_t xconn, xpc_object_t message, uint64_t id,
    struct xpc_pending_call *call)
{
	struct xpc_connection *conn;
	struct xpc_object *xo;
	mach_port_t local, sonce;
	uint64_t number;
	kern_return_t kr;
	bool client, first, kept, over;

	debugf("connection=%p, message=%p, id=%d", xconn, message, id);

	conn = xconn;
	xo = message;
	/*
	 * A reply goes on its request's send-once right, which it takes out
	 * first: no later send can name it. Once used, the reply goes nowhere.
	 * An unsent right the send left ours is released here, which tells the
	 * requester (xpc_pipe_release_reply). One the kernel took with a message
	 * it then refused (an endpoint it could not copy in) was destroyed
	 * there, which told the requester, and its name may already be
	 * another right's (xpc_pipe_send_reply). Either way the outcome is the
	 * requester's, not this connection's.
	 */
	if (call == NULL && xo->xo_xpc_type == _XPC_TYPE_DICTIONARY &&
	    (xo->xo_flags & _XPC_REPLY) != 0) {
		sonce = atomic_readandclear_32(&xo->xo_reply_once);
		if (sonce == MACH_PORT_NULL)
			return (false);
		local = (xo->xo_flags & _XPC_REPLY_PEER_PORT) != 0 ?
		    conn->xc_local_port : MACH_PORT_NULL;
		if (xpc_pipe_send_reply(message, sonce, local, id, &kept) == 0) {
			conn->xc_told = conn->xc_told || local != MACH_PORT_NULL;
			return (true);
		}
		if (kept)
			xpc_pipe_release_reply(sonce, id);
		return (false);
	}
	client = xpc_connection_is_client(conn);
	number = client ? id & ~XPC_ID_NUMBERED : conn->xc_conversation;
	if (client) {
		pthread_mutex_lock(&conn->xc_pending_lock);
		over = number <= conn->xc_over;
		first = number != conn->xc_opened;
		pthread_mutex_unlock(&conn->xc_pending_lock);
		if (over)
			return (false);
		if (first && !xpc_connection_open(conn, number)) {
			xpc_connection_lost(conn, number);
			return (false);
		}
		if (first)
			id |= XPC_ID_FIRST;
	}
	if (conn->xc_parent == NULL && atomic_load_acq_int(&conn->xc_cancelled))
		return (false);
	kr = xpc_pipe_send_request(message, conn->xc_remote_port,
	    conn->xc_local_port, id,
	    call != NULL ? call->xp_reply_port : MACH_PORT_NULL);

	if (kr != KERN_SUCCESS) {
		debugf("send failed, kr=%d", kr);
		if (kr == EPIPE && !xpc_connection_can_reconnect(conn))
			xpc_connection_cancel(conn);
		else
			xpc_connection_lost(conn, number);
		return (false);
	}
	conn->xc_told = true;
	return (true);
}

static void
xpc_connection_send_work(void *context)
{
	struct xpc_send_context *send;
	struct xpc_connection *conn;
	struct xpc_pending_call *call;
	bool sent;

	send = context;
	conn = send->xsc_connection;
	call = send->xsc_call;
	sent = false;
	/*
	 * What a server sent before it cancelled the peer goes, and arrives
	 * before the client is told (xpc_connection_part). A client's messages
	 * end with its cancel.
	 */
	if (conn->xc_parent != NULL ? !conn->xc_parted :
	    !atomic_load_acq_int(&conn->xc_cancelled))
		sent = xpc_send(conn, send->xsc_message, send->xsc_id, call);
	if (call != NULL) {
		/*
		 * No reply can come for a request that did not go out. Cancel,
		 * a loss and death complete their calls themselves; this is
		 * for one they leave listed, or that came after them.
		 */
		if (!sent && xpc_connection_claim(conn, call)) {
			dispatch_source_cancel(call->xp_reply_source);
			call->xp_response = xpc_retain(xpc_connection_drop_error(conn));
			if (xpc_connection_is_client(conn)) {
				/* Its handler learns of the loss, if it is one. */
				call->xp_lost_conn = xpc_retain(conn);
				call->xp_lost = send->xsc_id & ~XPC_ID_NUMBERED;
			}
			xpc_connection_dispatch_pending(conn, call);
		}
		/* No send names the reply port after this. */
		xpc_pending_release(call);
	}
	xpc_release(send->xsc_message);
	xpc_release(conn);
	free(send);
}

static void
xpc_connection_invoke_pending(void *context)
{
	struct xpc_pending_call *call;

	call = context;
	if (call->xp_lost_conn != NULL) {
		xpc_connection_learned(call->xp_lost_conn, call->xp_lost);
		xpc_release(call->xp_lost_conn);
		call->xp_lost_conn = NULL;
	}
	if (call->xp_handler != NULL)
		call->xp_handler(call->xp_response);
	if (call->xp_response != NULL)
		xpc_release(call->xp_response);
	call->xp_response = NULL;
	if (call->xp_handler != NULL)
		Block_release(call->xp_handler);
	call->xp_handler = NULL;
	if (call->xp_queue != NULL)
		dispatch_release(call->xp_queue);
	call->xp_queue = NULL;
	if (call->xp_reply_group != NULL) {
		dispatch_group_leave(call->xp_reply_group);
		dispatch_release(call->xp_reply_group);
		dispatch_group_leave(call->xp_all_replies);
		dispatch_release(call->xp_all_replies);
	}
	/* The completion's reference. */
	xpc_pending_release(call);
}

/*
 * The last reference: no source watches the reply port, no send names it,
 * and the handler has run. Only here is its receive right released.
 */
static void
xpc_pending_release(struct xpc_pending_call *call)
{

	if (atomic_fetchadd_int(&call->xp_refs, -1) != 1)
		return;
	if (call->xp_reply_source != NULL)
		dispatch_release(call->xp_reply_source);
	if (call->xp_reply_port != MACH_PORT_NULL)
		(void)mach_port_mod_refs(mach_task_self(), call->xp_reply_port,
		    MACH_PORT_RIGHT_RECEIVE, -1);
#ifdef XPC_CONSUMER_TESTING
	op500_pending_free(call);
#endif
	free(call);
}

/*
 * Detach call from xc_pending if it is still listed there. True makes the
 * caller the one path that completes it: its reply, word that none will
 * come, a request that did not go out, or the flush of
 * cancellation, interruption, the remote's death or destruction.
 */
static bool
xpc_connection_claim_locked(struct xpc_connection *conn,
    struct xpc_pending_call *call)
{

	if (!call->xp_listed)
		return (false);
	TAILQ_REMOVE(&conn->xc_pending, call, xp_link);
	call->xp_listed = false;
	return (true);
}

static bool
xpc_connection_claim(struct xpc_connection *conn, struct xpc_pending_call *call)
{
	bool claimed;

	pthread_mutex_lock(&conn->xc_pending_lock);
	claimed = xpc_connection_claim_locked(conn, call);
	pthread_mutex_unlock(&conn->xc_pending_lock);
	return (claimed);
}

/*
 * Join both groups under the pending lock, before a competing loss can
 * take the list and register its event. The completion owns both entries
 * and references through the end of the handler.
 */
static void
xpc_connection_track_reply(struct xpc_connection *conn,
    struct xpc_pending_call *call)
{

	if (conn->xc_reply_group == NULL)
		conn->xc_reply_group = dispatch_group_create();
	if (conn->xc_all_replies == NULL)
		conn->xc_all_replies = dispatch_group_create();
	call->xp_reply_group = conn->xc_reply_group;
	call->xp_all_replies = conn->xc_all_replies;
	dispatch_retain(call->xp_reply_group);
	dispatch_group_enter(call->xp_reply_group);
	dispatch_retain(call->xp_all_replies);
	dispatch_group_enter(call->xp_all_replies);
}

/*
 * A request that will get no reply: dropped unanswered (the server released
 * it, or exited holding it), or not sent. A connection that can reconnect
 * is interrupted; one that cannot is invalid once its remote is gone, and
 * interrupted while it lives.
 */
static xpc_object_t
xpc_connection_drop_error(struct xpc_connection *conn)
{

	if (atomic_load_acq_int(&conn->xc_cancelled))
		return (__DECONST(xpc_object_t, XPC_ERROR_CONNECTION_INVALID));
	if (!xpc_connection_can_reconnect(conn) &&
	    !xpc_connection_remote_alive(conn))
		return (__DECONST(xpc_object_t, XPC_ERROR_CONNECTION_INVALID));
	return (__DECONST(xpc_object_t, XPC_ERROR_CONNECTION_INTERRUPTED));
}

/*
 * The call's reply port: a receive right of its own, and a source on it that
 * takes the one message the request's send-once right can bring: the reply,
 * the word that the request was released (XPC_PIPE_UNANSWERED_ID), or the
 * kernel's MACH_NOTIFY_SEND_ONCE. The source holds the connection and
 * a reference on the call until its cancel handler. False: nothing was kept.
 *
 * The source runs on the connection's receive queue, as a reply did when it
 * came to the connection's own port: a suspended connection holds its replies
 * and their notifications until it is resumed. Cancel resumes that queue, and
 * its flush completes the calls on their own queues without it.
 */
static bool
xpc_connection_arm_reply(struct xpc_connection *conn,
    struct xpc_pending_call *call)
{
	dispatch_source_t source;
	mach_port_t port;

	if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE,
	    &port) != KERN_SUCCESS)
		return (false);
	/* Only a mark; a port without it works the same. */
	(void)mach_port_set_context(mach_task_self(), port,
	    XPC_REPLY_PORT_CONTEXT);
	source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, port, 0,
	    conn->xc_recv_queue);
	if (source == NULL) {
		(void)mach_port_mod_refs(mach_task_self(), port,
		    MACH_PORT_RIGHT_RECEIVE, -1);
		return (false);
	}
	call->xp_reply_port = port;
	call->xp_reply_source = source;
	call->xp_conn = xpc_retain(conn);
	atomic_add_int(&call->xp_refs, 1);
	dispatch_set_context(source, call);
	dispatch_source_set_event_handler_f(source, xpc_connection_reply_event);
	dispatch_source_set_cancel_handler_f(source,
	    xpc_connection_reply_cancelled);
	dispatch_resume(source);
	return (true);
}

/*
 * The reply port's one message, if it is there. Whatever it is, the source is
 * done after it. With take, a loss that this message is a sign of is looked for
 * and reported here. A caller without it does that itself: true tells it that no
 * reply will come, and leaves it the call. Runs on the receive queue.
 */
static bool
xpc_connection_handle_reply(struct xpc_pending_call *call, bool take)
{
	struct xpc_connection *conn;
	xpc_object_t result;
	mach_port_t remote;
	uint64_t id, number;
	int kr;
	bool claimed;

	conn = call->xp_conn;
	result = NULL;
	kr = xpc_pipe_receive(call->xp_reply_port, &remote, &result, &id);
	if (kr == MACH_RCV_TIMED_OUT || kr == MACH_RCV_INTERRUPTED)
		return (false);
	dispatch_source_cancel(call->xp_reply_source);
	if (kr != 0) {
		/*
		 * Word that the request was released, the kernel's notice, a
		 * message that is no reply, or a reply not read
		 * (xpc_pipe_receive's EMSGSIZE or ENOMEM): dropped. When the
		 * peer itself has gone, that comes first: then this request's
		 * handler learns of the loss, and what it sends is the next
		 * conversation's. The kernel's notice says so itself when the
		 * peer has introduced itself, as that peer's library sends word
		 * of a request that it releases. Its other signs, such as the
		 * death of the peer's port, can come later.
		 */
		if (kr == XPC_PIPE_PEER_HERE && MACH_PORT_VALID(remote))
			(void)mach_port_deallocate(mach_task_self(), remote);
		if (!take)
			return (true);
		if (xpc_connection_is_client(conn) &&
		    !atomic_load_acq_int(&conn->xc_cancelled)) {
			xpc_connection_take(conn);
			number = call->xp_id & ~XPC_ID_NUMBERED;
			if (kr == XPC_PIPE_SEND_ONCE &&
			    xpc_connection_introduced(conn, number))
				xpc_connection_drain_replies(conn, number);
		}
		xpc_connection_drop_call(conn, call);
		return (true);
	}
	/* The reply owns the header right it came with, if any. */
	((struct xpc_object *)result)->xo_reply_port = remote;
	xpc_connection_set_credentials(conn,
	    ((struct xpc_object *)result)->xo_audit_token);
	pthread_mutex_lock(&conn->xc_pending_lock);
	claimed = xpc_connection_claim_locked(conn, call);
	if (claimed && call->xp_queue == NULL)
		xpc_connection_track_reply(conn, call);
	pthread_mutex_unlock(&conn->xc_pending_lock);
	if (claimed) {
		/* Keep the message's right while the reply handler can run. */
		call->xp_response = xpc_retain(result);
		xpc_connection_dispatch_pending(conn, call);
		/* Queue the reply before reporting a dead header port. */
		xpc_connection_arm_peer_source(conn, remote, id);
	}
	xpc_release(result);
	if (claimed && take && remote == MACH_PORT_DEAD)
		xpc_connection_take(conn);
	return (false);
}

/* No reply will come for call. A loss reported before this has completed it. */
static void
xpc_connection_drop_call(struct xpc_connection *conn,
    struct xpc_pending_call *call)
{

	if (!xpc_connection_claim(conn, call))
		return;
	call->xp_response = xpc_retain(xpc_connection_drop_error(conn));
	xpc_connection_dispatch_pending(conn, call);
}

static void
xpc_connection_reply_event(void *context)
{
	struct xpc_pending_call *call;

	call = context;
	(void)xpc_connection_handle_reply(call, true);
}

/*
 * Conversation lost is over: handle the replies that are already on their calls'
 * ports, which the peer sent before it went, and then report the loss. It
 * completes the calls that get no reply, those included whose ports say so by
 * now: their handlers have to learn of it. Nothing when lost is not the current
 * conversation. With 0 there is no loss to report. Runs on the receive queue, as
 * the calls' sources do, so no call loses its connection here.
 */
static void
xpc_connection_drain_replies(struct xpc_connection *conn, uint64_t lost)
{
	struct xpc_pending_call *call, **calls;
	size_t count, i;

	count = i = 0;
	pthread_mutex_lock(&conn->xc_pending_lock);
	if (lost != 0 &&
	    (lost != conn->xc_conversation || lost <= conn->xc_over)) {
		pthread_mutex_unlock(&conn->xc_pending_lock);
		return;
	}
	TAILQ_FOREACH(call, &conn->xc_pending, xp_link)
		count++;
	calls = count != 0 ? malloc(count * sizeof(*calls)) : NULL;
	if (calls != NULL) {
		TAILQ_FOREACH(call, &conn->xc_pending, xp_link) {
			atomic_add_int(&call->xp_refs, 1);
			calls[i++] = call;
		}
	}
	pthread_mutex_unlock(&conn->xc_pending_lock);
	for (count = i, i = 0; i < count; i++) {
		if (xpc_connection_handle_reply(calls[i], false))
			continue;
		xpc_pending_release(calls[i]);
		calls[i] = NULL;
	}
	if (lost != 0)
		xpc_connection_lost(conn, lost);
	for (i = 0; i < count; i++) {
		if (calls[i] == NULL)
			continue;
		xpc_connection_drop_call(conn, calls[i]);
		xpc_pending_release(calls[i]);
	}
	free(calls);
}

static void
xpc_connection_reply_cancelled(void *context)
{
	struct xpc_pending_call *call;
	struct xpc_connection *conn;

	call = context;
	conn = call->xp_conn;
	call->xp_conn = NULL;
	xpc_pending_release(call);
	xpc_release(conn);
}

/* Called only by the unique owner of a detached pending entry. */
static void
xpc_connection_dispatch_pending(struct xpc_connection *conn,
    struct xpc_pending_call *call)
{
	if (call->xp_queue == NULL)
		call->xp_queue = xpc_connection_reply_queue(conn);
	dispatch_async_f(call->xp_queue, call, xpc_connection_invoke_pending);
}

static void
xpc_connection_take_pending(struct xpc_connection *conn,
    struct xpc_pending_head *pending)
{
	struct xpc_pending_call *call;

	TAILQ_INIT(pending);
	TAILQ_CONCAT(pending, &conn->xc_pending, xp_link);
	TAILQ_FOREACH(call, pending, xp_link)
		call->xp_listed = false;
}

/* Not 0, lost is the conversation whose end completes these calls. */
static void
xpc_connection_complete_pending(struct xpc_connection *conn,
    struct xpc_pending_head *pending, xpc_object_t error, uint64_t lost)
{
	struct xpc_pending_call *call;

	while ((call = TAILQ_FIRST(pending)) != NULL) {
		TAILQ_REMOVE(pending, call, xp_link);
		/* A reply or notification that comes now finds the call taken. */
		dispatch_source_cancel(call->xp_reply_source);
		call->xp_response = xpc_retain(error);
		if (lost != 0) {
			call->xp_lost_conn = xpc_retain(conn);
			call->xp_lost = lost;
		}
		xpc_connection_dispatch_pending(conn, call);
	}
}

static void
xpc_connection_invoke_event(void *context)
{
	struct xpc_event_context *event;
	struct xpc_connection *conn;
	xpc_handler_t handler;
	bool last;

	event = context;
	conn = event->xec_connection;
	/* After cancellation, the INVALID is the only event left to deliver. */
	last = event->xec_event == XPC_ERROR_CONNECTION_INVALID;
	if (event->xec_lost != 0)
		xpc_connection_learned(conn, event->xec_lost);
	handler = NULL;
	if (last || !atomic_load_acq_int(&conn->xc_cancelled)) {
		pthread_mutex_lock(&conn->xc_lock);
		if (conn->xc_handler != NULL)
			handler = (xpc_handler_t)Block_copy(conn->xc_handler);
		pthread_mutex_unlock(&conn->xc_lock);
	}
	if (handler != NULL) {
		handler(event->xec_event);
		Block_release(handler);
	}
	if (last) {
		/* The final event: drop the handler. */
		pthread_mutex_lock(&conn->xc_lock);
		handler = conn->xc_handler;
		conn->xc_handler = NULL;
		pthread_mutex_unlock(&conn->xc_lock);
		if (handler != NULL)
			Block_release(handler);
	}
	/* A message's header right goes with its last reference. */
	xpc_release(event->xec_event);
	xpc_release(event->xec_connection);
	free(event);
}

/* Not 0, lost is the conversation whose end this event reports. */
static void
xpc_connection_dispatch_event(struct xpc_connection *conn, xpc_object_t event,
    dispatch_group_t replies, uint64_t lost)
{
	struct xpc_event_context *delivery;

	/* Held on the receive queue until activation; the handler is read then. */
	delivery = malloc(sizeof(*delivery));
	if (delivery == NULL) {
		if (lost != 0)
			xpc_connection_learned(conn, lost);
		return;
	}
	delivery->xec_connection = xpc_retain(conn);
	delivery->xec_event = xpc_retain(event);
	delivery->xec_lost = lost;
	if (replies != NULL)
		dispatch_group_notify_f(replies, conn->xc_recv_queue, delivery,
		    xpc_connection_invoke_event);
	else
		dispatch_async_f(conn->xc_recv_queue, delivery,
		    xpc_connection_invoke_event);
}

/* The connection's end: INVALID for each call that waits, and the last event. */
static bool
xpc_connection_report_cancel(struct xpc_connection *conn)
{
	struct xpc_pending_head pending;
	dispatch_group_t active, sealed, replies;
	xpc_object_t error;

	pthread_mutex_lock(&conn->xc_pending_lock);
	if (atomic_load_acq_int(&conn->xc_cancelled)) {
		pthread_mutex_unlock(&conn->xc_pending_lock);
		return (false);
	}

	atomic_store_rel_int(&conn->xc_cancelled, 1);
	error = __DECONST(xpc_object_t, XPC_ERROR_CONNECTION_INVALID);
	active = conn->xc_reply_group;
	sealed = conn->xc_interrupted_replies;
	replies = conn->xc_all_replies;
	conn->xc_reply_group = NULL;
	conn->xc_interrupted_replies = NULL;
	conn->xc_all_replies = NULL;
	xpc_connection_take_pending(conn, &pending);
	pthread_mutex_unlock(&conn->xc_pending_lock);

	if (active != NULL)
		dispatch_release(active);
	if (sealed != NULL)
		dispatch_release(sealed);
	xpc_connection_complete_pending(conn, &pending, error, 0);
	xpc_connection_dispatch_event(conn, error, replies, 0);
	if (replies != NULL)
		dispatch_release(replies);
	return (true);
}

/*
 * Conversations. A client's messages to one peer are a conversation, and each
 * carries its number. It ends when the client loses the peer, or the message
 * that would make one: this conversation is over at once, but the next one is
 * not current before the program learns of the loss. So what the program sent
 * without knowing has the old number: it is not sent, and the listener drops
 * what was on its way. What it sends once it knows makes a new peer.
 *
 * Every sign of a loss comes here with the number it is about: a refused send,
 * a failed lookup, the word of the listener's side (XPC_PIPE_PEER_GONE_ID), the
 * death of the peer's port or of the remote, the last send right to the
 * client's port, the kernel's notice for a request that a peer had which
 * introduced itself. A sign of a conversation that is over says nothing, so each
 * loss is told once, whichever sign is first: one INTERRUPTED for the handler
 * and one for each request that waits.
 *
 * A connection that is no client has one conversation, which it goes on with.
 * No lock is held here. Safe on any queue: nothing is received.
 */
static void
xpc_connection_lost(struct xpc_connection *conn, uint64_t number)
{
	struct xpc_pending_head pending;
	dispatch_group_t old, replies;
	xpc_object_t error;

	/* The listener itself is gone: the final INVALID says it. */
	if (conn->xc_from_endpoint && !xpc_connection_remote_alive(conn))
		return;
	old = NULL;
	pthread_mutex_lock(&conn->xc_pending_lock);
	if (atomic_load_acq_int(&conn->xc_cancelled) ||
	    number != conn->xc_conversation || number <= conn->xc_over) {
		pthread_mutex_unlock(&conn->xc_pending_lock);
		return;
	}
	conn->xc_over = number;
	if (conn->xc_reply_group != NULL) {
		old = conn->xc_interrupted_replies;
		conn->xc_interrupted_replies = conn->xc_reply_group;
		conn->xc_reply_group = NULL;
	}
	/*
	 * The event comes after the replies before it. A conversation that was
	 * not opened (a failed lookup) had none, and waits for the last one's.
	 */
	replies = conn->xc_interrupted_replies;
	if (replies != NULL)
		dispatch_retain(replies);
	xpc_connection_take_pending(conn, &pending);
	pthread_mutex_unlock(&conn->xc_pending_lock);
	if (old != NULL)
		dispatch_release(old);
	error = __DECONST(xpc_object_t, XPC_ERROR_CONNECTION_INTERRUPTED);
	xpc_connection_complete_pending(conn, &pending, error, number);
	xpc_connection_dispatch_event(conn, error, replies, number);
	if (replies != NULL)
		dispatch_release(replies);
}

/*
 * The program is about to learn that conversation number is over, from its
 * event handler or from the reply handler of a request the loss completed:
 * what it sends from here on belongs to the next one.
 */
static void
xpc_connection_learned(struct xpc_connection *conn, uint64_t number)
{

	if (!xpc_connection_is_client(conn))
		return;
	pthread_mutex_lock(&conn->xc_pending_lock);
	if (number == conn->xc_conversation && number <= conn->xc_over)
		conn->xc_conversation++;
	pthread_mutex_unlock(&conn->xc_pending_lock);
}

/* The peer of conversation number has introduced itself. */
static bool
xpc_connection_introduced(struct xpc_connection *conn, uint64_t number)
{
	bool introduced;

	pthread_mutex_lock(&conn->xc_pending_lock);
	introduced = number != 0 && number == conn->xc_introduced;
	pthread_mutex_unlock(&conn->xc_pending_lock);
	return (introduced);
}

static void
xpc_connection_resume_all(struct xpc_connection *conn)
{
	u_int count;

	if (conn->xc_recv_queue == NULL)
		return;

	for (;;) {
		count = atomic_load_acq_int(&conn->xc_suspend_count);
		if (count == 0)
			break;
		if (!atomic_cmpset_int(&conn->xc_suspend_count, count, count - 1))
			continue;
		dispatch_resume(conn->xc_recv_queue);
	}
}

/*
 * Release the receive right and the send right the connection made, not the
 * name: a send right held elsewhere in this task becomes a dead name.
 */
static void
xpc_connection_release_local(mach_port_t port, bool send)
{

	if (send)
		(void)mach_port_deallocate(mach_task_self(), port);
	(void)mach_port_mod_refs(mach_task_self(), port,
	    MACH_PORT_RIGHT_RECEIVE, -1);
}

static void
xpc_connection_release_sends(struct xpc_connection *conn)
{

	if (conn->xc_send_queue != NULL &&
	    atomic_cmpset_int(&conn->xc_sends_held, 1, 0))
		dispatch_resume(conn->xc_send_queue);
}

static void
xpc_connection_drop_rights(void *context)
{
	struct xpc_connection *conn;
	mach_port_t local, remote, peer;
	bool send;

	conn = context;
	local = remote = MACH_PORT_NULL;
	send = false;
	pthread_mutex_lock(&conn->xc_remote_lock);
	peer = conn->xc_peer_port;
	conn->xc_peer_port = MACH_PORT_NULL;
	if (conn->xc_owns_remote_port) {
		remote = conn->xc_remote_port;
		conn->xc_remote_port = MACH_PORT_NULL;
		conn->xc_owns_remote_port = false;
	}
	if (conn->xc_owns_local_port) {
		local = conn->xc_local_port;
		send = conn->xc_owns_local_send;
		conn->xc_local_port = MACH_PORT_NULL;
		conn->xc_owns_local_port = false;
		conn->xc_owns_local_send = false;
	}
	pthread_mutex_unlock(&conn->xc_remote_lock);
	if (MACH_PORT_VALID(peer))
		(void)mach_port_deallocate(mach_task_self(), peer);
	if (remote != MACH_PORT_NULL) {
#ifdef XPC_CONSUMER_TESTING
		op500_port_release(conn, remote, 1);
#endif
		(void)mach_port_deallocate(mach_task_self(), remote);
	}
	if (local != MACH_PORT_NULL) {
#ifdef XPC_CONSUMER_TESTING
		op500_port_release(conn, local, 2);
#endif
		xpc_connection_release_local(local, send);
	}
	xpc_release(conn);
}

/* Cancellation releases the rights behind any send already queued. */
static void
xpc_connection_release_rights(struct xpc_connection *conn)
{

	xpc_retain(conn);
	if (conn->xc_send_queue != NULL)
		dispatch_async_f(conn->xc_send_queue, conn,
		    xpc_connection_drop_rights);
	else
		xpc_connection_drop_rights(conn);
}

/* How long a server waits for a client in another process that has no room. */
#define XPC_PART_TIMEOUT_MS	1000

/*
 * The last thing on a cancelled peer's send queue, behind all that the server
 * sent and before the peer's rights go: tell the client that this conversation
 * is over, and leave the listener's list. Until then the listener drops the
 * client's messages in silence, so that its word does not overtake the peer's.
 *
 * A full port of a client in this process is waited for: nothing else tells
 * that client. Another process needs no wait when something of this peer has
 * reached it, as it then watches the peer's port, whose death comes next. It is
 * waited for otherwise, but not for long: it may hang.
 */
static void
xpc_connection_part(void *context)
{
	struct xpc_connection *conn;
	mach_msg_timeout_t timeout;

	conn = context;
	conn->xc_parted = true;
	if (conn->xc_client_number != 0 && conn->xc_owns_remote_port) {
		if (conn->xc_remote_pid == getpid())
			timeout = XPC_PIPE_NOTE_WAIT;
		else
			timeout = conn->xc_told ? 0 : XPC_PART_TIMEOUT_MS;
		(void)xpc_pipe_send_note(conn->xc_remote_port,
		    XPC_PIPE_PEER_GONE_ID, MACH_PORT_NULL,
		    conn->xc_client_number, timeout);
	}
	xpc_connection_unlist(conn);
	xpc_release(conn);
}

/* A cancelled peer leaves its listener's list. */
static void
xpc_connection_unlist(struct xpc_connection *conn)
{
	struct xpc_connection *parent;

	parent = conn->xc_parent;
	if (parent == NULL || !conn->xc_listed)
		return;
	pthread_mutex_lock(&parent->xc_lock);
	TAILQ_REMOVE(&parent->xc_peers, conn, xc_link);
	conn->xc_listed = false;
	pthread_mutex_unlock(&parent->xc_lock);
	xpc_release(conn);
	xpc_release(parent);
}

/*
 * A cancelled listener ends its live peers, each as if the program had
 * cancelled it: its handler gets INVALID, and its client is told. A peer that
 * the listener's handler still has is cancelled when that returns, by when it
 * has a handler of its own to be told (xpc_connection_receive_one).
 */
static void
xpc_connection_cancel_peers(struct xpc_connection *conn)
{
	struct xpc_connection *peer;

	for (;;) {
		pthread_mutex_lock(&conn->xc_lock);
		TAILQ_FOREACH(peer, &conn->xc_peers, xc_link)
			if (!peer->xc_new &&
			    !atomic_load_acq_int(&peer->xc_cancelled))
				break;
		if (peer != NULL)
			xpc_retain(peer);
		pthread_mutex_unlock(&conn->xc_lock);
		if (peer == NULL)
			return;
		/* Outside the lock: the peer takes it to leave the list. */
		xpc_connection_cancel(peer);
		xpc_release(peer);
	}
}

static dispatch_queue_t
xpc_connection_reply_queue(struct xpc_connection *conn)
{
	dispatch_queue_t queue;

	/* DISPATCH_TARGET_QUEUE_DEFAULT when no target queue was set. */
	pthread_mutex_lock(&conn->xc_lock);
	queue = conn->xc_target_queue;
	if (queue == NULL)
		queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
	dispatch_retain(queue);
	pthread_mutex_unlock(&conn->xc_lock);
	return (queue);
}

static void
xpc_connection_source_cancelled(void *context)
{
	struct xpc_connection *conn;

	conn = context;
#ifdef XPC_CONSUMER_TESTING
	op500_source_cancelled(conn);
#endif
	if (atomic_fetchadd_int(&conn->xc_source_cancel_count, -1) == 1) {
		xpc_connection_release_rights(conn);
		xpc_release(conn);
	}
}

static bool
xpc_connection_cancel_sources(struct xpc_connection *conn)
{
	dispatch_source_t sources[3];
	u_int count, i;

	xpc_connection_resume_all(conn);
	if (!atomic_cmpset_int(&conn->xc_sources_cancelled, 0, 1))
		return (atomic_load_acq_int(&conn->xc_source_cancel_count) != 0);

	count = 0;
	if (conn->xc_recv_source != NULL) {
		sources[count++] = conn->xc_recv_source;
		conn->xc_recv_source = NULL;
	}
	pthread_mutex_lock(&conn->xc_remote_lock);
	if (conn->xc_send_source != NULL) {
		sources[count++] = conn->xc_send_source;
		conn->xc_send_source = NULL;
	}
	if (conn->xc_peer_source != NULL) {
		sources[count++] = conn->xc_peer_source;
		conn->xc_peer_source = NULL;
	}
	pthread_mutex_unlock(&conn->xc_remote_lock);
	if (count == 0)
		return (false);

	conn->xc_source_cancel_count = count;
	xpc_retain(conn);
	for (i = 0; i < count; i++) {
		dispatch_source_set_cancel_handler_f(sources[i],
		    xpc_connection_source_cancelled);
		dispatch_source_cancel(sources[i]);
		dispatch_release(sources[i]);
	}

	return (true);
}

void
xpc_connection_destroy(struct xpc_connection *conn)
{
	struct xpc_pending_head pending;
	struct xpc_connection *peer;
	xpc_finalizer_t finalizer;
	void *context;

	pthread_mutex_lock(&conn->xc_pending_lock);
	atomic_store_rel_int(&conn->xc_cancelled, 1);
	xpc_connection_take_pending(conn, &pending);
	pthread_mutex_unlock(&conn->xc_pending_lock);
	xpc_connection_complete_pending(conn, &pending,
	    __DECONST(xpc_object_t, XPC_ERROR_CONNECTION_INVALID), 0);
	xpc_connection_release_sends(conn);
	if (xpc_connection_cancel_sources(conn))
		return;
	if (atomic_load_acq_int(&conn->xc_source_cancel_count) != 0)
		return;

	while ((peer = TAILQ_FIRST(&conn->xc_peers)) != NULL) {
		TAILQ_REMOVE(&conn->xc_peers, peer, xc_link);
		peer->xc_parent = NULL;
		xpc_connection_cancel(peer);
		xpc_release(peer);
	}

	if (conn->xc_handler != NULL) {
		Block_release(conn->xc_handler);
		conn->xc_handler = NULL;
	}
	if (conn->xc_owns_remote_port &&
	    conn->xc_remote_port != MACH_PORT_NULL) {
#ifdef XPC_CONSUMER_TESTING
		op500_port_release(conn, conn->xc_remote_port, 1);
#endif
		(void)mach_port_deallocate(mach_task_self(), conn->xc_remote_port);
		conn->xc_remote_port = MACH_PORT_NULL;
	}
	if (MACH_PORT_VALID(conn->xc_peer_port))
		(void)mach_port_deallocate(mach_task_self(), conn->xc_peer_port);
	if (conn->xc_owns_local_port && conn->xc_local_port != MACH_PORT_NULL) {
#ifdef XPC_CONSUMER_TESTING
		op500_port_release(conn, conn->xc_local_port, 2);
#endif
		xpc_connection_release_local(conn->xc_local_port,
		    conn->xc_owns_local_send);
		conn->xc_local_port = MACH_PORT_NULL;
		conn->xc_owns_local_send = false;
	}
	if (conn->xc_send_queue != NULL) {
		dispatch_release(conn->xc_send_queue);
		conn->xc_send_queue = NULL;
	}
	if (conn->xc_recv_queue != NULL) {
		dispatch_release(conn->xc_recv_queue);
		conn->xc_recv_queue = NULL;
	}
	if (conn->xc_reply_group != NULL)
		dispatch_release(conn->xc_reply_group);
	if (conn->xc_interrupted_replies != NULL)
		dispatch_release(conn->xc_interrupted_replies);
	if (conn->xc_all_replies != NULL)
		dispatch_release(conn->xc_all_replies);
	if (conn->xc_target_queue != NULL) {
		dispatch_release(conn->xc_target_queue);
		conn->xc_target_queue = NULL;
	}

	free(__DECONST(char *, conn->xc_name));
	conn->xc_name = NULL;
	finalizer = conn->xc_finalizer;
	context = conn->xc_context;
	conn->xc_finalizer = NULL;
	conn->xc_context = NULL;
	if (finalizer != NULL)
		finalizer(context);
	pthread_mutex_destroy(&conn->xc_remote_lock);
	pthread_mutex_destroy(&conn->xc_pending_lock);
	pthread_mutex_destroy(&conn->xc_lock);
	free(conn);
}

/*
 * The remote is dead, a client's service or listener, or a peer's client. What
 * it sent before that is on our ports by now and comes first. Runs on the
 * receive queue.
 */
static void
xpc_connection_remote_dead(void *context)
{
	struct xpc_connection *conn = context;
	uint64_t number;

	if (!xpc_connection_is_client(conn)) {
		xpc_connection_cancel(conn);
		return;
	}
	xpc_connection_take(conn);
	if (xpc_connection_can_reconnect(conn)) {
		/* Conversation 1 has its remote before it is opened. */
		pthread_mutex_lock(&conn->xc_pending_lock);
		number = conn->xc_opened != 0 ? conn->xc_opened : 1;
		pthread_mutex_unlock(&conn->xc_pending_lock);
		xpc_connection_drain_replies(conn, number);
		return;
	}
	xpc_connection_drain_replies(conn, 0);
	/* Behind the messages just taken, which a cancel now would drop. */
	xpc_retain(conn);
	dispatch_async(conn->xc_recv_queue, ^{
		xpc_connection_cancel(conn);
		xpc_release(conn);
	});
}

/*
 * A client is a connection to a service's name or from an endpoint: the side
 * that begins conversations.
 */
static bool
xpc_connection_is_client(struct xpc_connection *conn)
{

	return (conn->xc_parent == NULL && !conn->xc_listener &&
	    (conn->xc_from_endpoint || conn->xc_mach_service ||
	    xpc_connection_can_reconnect(conn)));
}

static bool
xpc_connection_can_reconnect(struct xpc_connection *conn)
{
	return (conn->xc_parent == NULL && conn->xc_name != NULL &&
	    conn->xc_owns_remote_port &&
	    !(conn->xc_flags & XPC_CONNECTION_MACH_SERVICE_LISTENER));
}

static dispatch_source_t
xpc_connection_send_source(struct xpc_connection *conn, mach_port_t port)
{
	dispatch_source_t source;

	source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_SEND, port,
	    DISPATCH_MACH_SEND_DEAD, conn->xc_recv_queue);
	if (source == NULL)
		return (NULL);
	dispatch_set_context(source, conn);
	dispatch_source_set_event_handler(source, ^{
		/* A copied callback from a retired registration is stale. */
		bool current;
		pthread_mutex_lock(&conn->xc_remote_lock);
		current = conn->xc_send_source == source &&
		    conn->xc_remote_port == port && !atomic_load_acq_int(&conn->xc_cancelled);
		pthread_mutex_unlock(&conn->xc_remote_lock);
		if (current)
			xpc_connection_remote_dead(conn);
	});
	return (source);
}

static void
xpc_connection_arm_send_source(struct xpc_connection *conn)
{
	pthread_mutex_lock(&conn->xc_remote_lock);
	if (conn->xc_send_source != NULL ||
	    conn->xc_remote_port == MACH_PORT_NULL || atomic_load_acq_int(&conn->xc_cancelled) ||
	    conn->xc_sources_cancelled) {
		pthread_mutex_unlock(&conn->xc_remote_lock);
		return;
	}
	conn->xc_send_source = xpc_connection_send_source(conn,
	    conn->xc_remote_port);
	if (conn->xc_send_source != NULL)
		dispatch_resume(conn->xc_send_source);
	pthread_mutex_unlock(&conn->xc_remote_lock);
}

/*
 * Ask the kernel to say when no send right to the client's port is left, for
 * conversation xc_opened. The client's messages, and nothing else, make those
 * rights, one each; the listener's peer keeps one until it is cancelled or its
 * process exits. A notice counts from the right xc_first_make on, and what was
 * made before belongs to an earlier conversation. It comes at once when that
 * right has been made and none is left. A client that has a right of its own
 * is not told. Caller holds xc_remote_lock and xc_pending_lock.
 */
static void
xpc_connection_watch_senders(struct xpc_connection *conn)
{
	mach_port_t previous;

	if (!conn->xc_owns_local_port || conn->xc_owns_local_send)
		return;
	previous = MACH_PORT_NULL;
	if (mach_port_request_notification(mach_task_self(),
	    conn->xc_local_port, MACH_NOTIFY_NO_SENDERS, conn->xc_first_make,
	    conn->xc_local_port, MACH_MSG_TYPE_MAKE_SEND_ONCE, &previous) ==
	    KERN_SUCCESS && MACH_PORT_VALID(previous))
		(void)mach_port_deallocate(mach_task_self(), previous);
}

/*
 * The first message of a conversation is about to go. A service's name is
 * looked up again for each one but the first, which has the right from the
 * activation; an endpoint's client goes on with the listener's own port. False:
 * no remote, or the connection was cancelled. Runs on the send queue.
 */
static bool
xpc_connection_open(struct xpc_connection *conn, uint64_t number)
{
	mach_port_status_t status;
	mach_msg_type_number_t count;
	mach_port_t replacement, old_port;
	dispatch_source_t replacement_source, old_source;
	dispatch_group_t replies;
	kern_return_t kr;
	bool look_up;

	if (atomic_load_acq_int(&conn->xc_cancelled) || conn->xc_sources_cancelled)
		return (false);
	replacement = old_port = MACH_PORT_NULL;
	replacement_source = old_source = NULL;
	look_up = number != 1 && xpc_connection_can_reconnect(conn);
	if (look_up) {
#ifdef XPC_CONSUMER_TESTING
		kr = op502_lookup(bootstrap_port, conn->xc_name, &replacement);
#else
		kr = bootstrap_look_up(bootstrap_port, conn->xc_name,
		    &replacement);
#endif
		if (kr != KERN_SUCCESS)
			return (false);
	}
	pthread_mutex_lock(&conn->xc_remote_lock);
	pthread_mutex_lock(&conn->xc_pending_lock);
	if (look_up && !atomic_load_acq_int(&conn->xc_cancelled))
		replacement_source = xpc_connection_send_source(conn,
		    replacement);
	/* cancel sets xc_cancelled under xc_pending_lock: it stays as it is. */
	if (atomic_load_acq_int(&conn->xc_cancelled) ||
	    (look_up && replacement_source == NULL)) {
		pthread_mutex_unlock(&conn->xc_pending_lock);
		pthread_mutex_unlock(&conn->xc_remote_lock);
		if (look_up)
			(void)mach_port_deallocate(mach_task_self(), replacement);
		return (false);
	}
	/* What watched the last conversation's peer says nothing of this one. */
	xpc_connection_retire_peer_source(conn);
	if (look_up) {
		old_source = conn->xc_send_source;
		old_port = conn->xc_remote_port;
		conn->xc_remote_pid = 0;
		conn->xc_remote_port = replacement;
		conn->xc_send_source = replacement_source;
	}
	replies = conn->xc_interrupted_replies;
	conn->xc_interrupted_replies = NULL;
	conn->xc_opened = number;
	count = MACH_PORT_RECEIVE_STATUS_COUNT;
	if (conn->xc_owns_local_port &&
	    mach_port_get_attributes(mach_task_self(), conn->xc_local_port,
	    MACH_PORT_RECEIVE_STATUS, (mach_port_info_t)&status, &count) ==
	    KERN_SUCCESS) {
		conn->xc_first_make = status.mps_mscount + 1;
		xpc_connection_watch_senders(conn);
	}
	pthread_mutex_unlock(&conn->xc_pending_lock);
	if (replies != NULL)
		dispatch_release(replies);
	if (replacement_source != NULL)
		dispatch_resume(replacement_source);
	if (old_source != NULL) {
		/* Keep the old name until this registration has detached. */
		xpc_retain(conn);
		dispatch_source_set_cancel_handler(old_source, ^{
#ifdef XPC_CONSUMER_TESTING
			op500_port_release(conn, old_port, 3);
#endif
			(void)mach_port_deallocate(mach_task_self(), old_port);
			xpc_release(conn);
		});
		dispatch_source_cancel(old_source);
		dispatch_release(old_source);
	} else if (old_port != MACH_PORT_NULL) {
#ifdef XPC_CONSUMER_TESTING
		op500_port_release(conn, old_port, 3);
#endif
		(void)mach_port_deallocate(mach_task_self(), old_port);
	}
	pthread_mutex_unlock(&conn->xc_remote_lock);
	return (true);
}

/*
 * The kernel says that no send right to the client's port is left, and that
 * made is the count of those there ever were: the conversation that asked has
 * lost its peer, unless the last right was an earlier one's. That notice used
 * up the request, so it is made again. Runs on the receive queue.
 */
static void
xpc_connection_no_senders(struct xpc_connection *conn, mach_port_mscount_t made)
{
	uint64_t number;

	number = 0;
	pthread_mutex_lock(&conn->xc_remote_lock);
	pthread_mutex_lock(&conn->xc_pending_lock);
	if (conn->xc_opened > conn->xc_over &&
	    !atomic_load_acq_int(&conn->xc_cancelled)) {
		if ((int32_t)(made - conn->xc_first_make) >= 0)
			number = conn->xc_opened;
		else
			xpc_connection_watch_senders(conn);
	}
	pthread_mutex_unlock(&conn->xc_pending_lock);
	pthread_mutex_unlock(&conn->xc_remote_lock);
	if (number != 0)
		xpc_connection_drain_replies(conn, number);
}

static void
xpc_connection_retire_peer_source(struct xpc_connection *conn)
{
	dispatch_source_t source;
	mach_port_t port;

	/* Caller holds xc_remote_lock. Keep the name until dispatch detaches. */
	source = conn->xc_peer_source;
	port = conn->xc_peer_port;
	conn->xc_peer_source = NULL;
	conn->xc_peer_port = MACH_PORT_NULL;
	if (source == NULL)
		return;
	xpc_retain(conn);
	dispatch_source_set_cancel_handler(source, ^{
		(void)mach_port_deallocate(mach_task_self(), port);
		xpc_release(conn);
	});
	dispatch_source_cancel(source);
	dispatch_release(source);
}

/*
 * Watch the port that a message of the peer's, with this ID, came with: it dies
 * with the peer. Only a message of the conversation that is open counts; an
 * older listener's, without a number, is taken for one.
 */
static void
xpc_connection_arm_peer_source(struct xpc_connection *conn, mach_port_t port,
    uint64_t id)
{
	dispatch_source_t source;
	mach_port_type_t type;
	uint64_t number;
	bool open;

	if (port == MACH_PORT_NULL || conn->xc_listener || conn->xc_parent != NULL)
		return;
	pthread_mutex_lock(&conn->xc_remote_lock);
	pthread_mutex_lock(&conn->xc_pending_lock);
	if (!xpc_connection_is_client(conn)) {
		number = conn->xc_conversation;
		open = number > conn->xc_over;
	} else {
		number = XPC_ID_CONVERSATION(id) != 0 ?
		    XPC_ID_CONVERSATION(id) & ~XPC_ID_NUMBERED : conn->xc_opened;
		open = number == conn->xc_opened && number > conn->xc_over;
	}
	pthread_mutex_unlock(&conn->xc_pending_lock);
	if (conn->xc_peer_port != MACH_PORT_NULL ||
	    atomic_load_acq_int(&conn->xc_cancelled) ||
	    conn->xc_sources_cancelled || !open)
		goto out;
	if (port == MACH_PORT_DEAD) {
		/*
		 * Copyout can report death without installing a name. The
		 * caller's xpc_connection_take() finds it.
		 */
		if (conn->xc_remote_pid != getpid()) {
			conn->xc_peer_port = port;
			conn->xc_peer_number = number;
		}
		goto out;
	}
	if (mach_port_type(mach_task_self(), port, &type) != KERN_SUCCESS ||
	    (type & MACH_PORT_TYPE_RECEIVE) != 0 ||
	    (type & (MACH_PORT_TYPE_SEND | MACH_PORT_TYPE_DEAD_NAME)) == 0 ||
	    !xpc_port_add_ref(port))
		goto out;
	/* A dead name at registration also produces DISPATCH_MACH_SEND_DEAD. */
	source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_SEND, port,
	    DISPATCH_MACH_SEND_DEAD, conn->xc_recv_queue);
	if (source == NULL) {
		(void)mach_port_deallocate(mach_task_self(), port);
		goto out;
	}
	conn->xc_peer_source = source;
	conn->xc_peer_port = port;
	conn->xc_peer_number = number;
	dispatch_set_context(source, conn);
	dispatch_source_set_event_handler(source, ^{
		if (!atomic_load_acq_int(&conn->xc_cancelled))
			xpc_connection_take(conn);
	});
	dispatch_resume(source);
out:
	pthread_mutex_unlock(&conn->xc_remote_lock);
}

/* The watched port is dead, and its conversation, *number, is not over. */
static bool
xpc_connection_peer_died(struct xpc_connection *conn, uint64_t *number)
{
	mach_port_type_t type;
	mach_port_t port;
	bool dead;

	pthread_mutex_lock(&conn->xc_remote_lock);
	port = conn->xc_peer_port;
	*number = conn->xc_peer_number;
	dead = port == MACH_PORT_DEAD || (port != MACH_PORT_NULL &&
	    mach_port_type(mach_task_self(), port, &type) == KERN_SUCCESS &&
	    (type & MACH_PORT_TYPE_DEAD_NAME) != 0);
	if (dead) {
		pthread_mutex_lock(&conn->xc_pending_lock);
		dead = *number == conn->xc_conversation &&
		    *number > conn->xc_over;
		pthread_mutex_unlock(&conn->xc_pending_lock);
	}
	pthread_mutex_unlock(&conn->xc_remote_lock);
	return (dead);
}

/*
 * Receive until the connection's port is empty. One source event can stand for
 * several queued messages, and a full queue takes no new message to raise
 * another. Then, if the peer's port is dead, report that: all the peer sent, its
 * word that it is gone included, was on our port before its own died, so the
 * port is emptied once more after the death was seen, and replies that are on
 * their ports go first. Runs on the receive queue, as every receive does.
 */
static void
xpc_connection_take(struct xpc_connection *conn)
{
	uint64_t number;

	while (xpc_connection_receive_one(conn))
		;
	if (atomic_load_acq_int(&conn->xc_cancelled) ||
	    !xpc_connection_peer_died(conn, &number))
		return;
	while (xpc_connection_receive_one(conn))
		;
	xpc_connection_drain_replies(conn, number);
}

static void
xpc_connection_set_credentials(struct xpc_connection *conn, audit_token_t *tok)
{
	uid_t uid;
	gid_t gid;
	pid_t pid;
	au_asid_t asid;

	if (tok == NULL)
		return;

	audit_token_to_au32(*tok, NULL, &uid, &gid, NULL, NULL, &pid, &asid,
	    NULL);

	pthread_mutex_lock(&conn->xc_remote_lock);
	conn->xc_remote_euid = uid;
	conn->xc_remote_guid = gid;
	conn->xc_remote_pid = pid;
	conn->xc_remote_asid = asid;
	pthread_mutex_unlock(&conn->xc_remote_lock);
}

/*
 * A listener's peer holds a send right to its client's port, so its messages
 * need none of theirs: the server may keep a message after it cancelled the
 * peer, and the client is told at the cancel.
 */
static void
xpc_connection_release_header(xpc_object_t message)
{
	struct xpc_object *xo;

	xo = message;
	if (MACH_PORT_VALID(xo->xo_reply_port))
		(void)mach_port_deallocate(mach_task_self(), xo->xo_reply_port);
	xo->xo_reply_port = MACH_PORT_NULL;
}

/*
 * A listener has no peer for this message, and must make none: tell its client
 * that the conversation, if it has a number, is over. Before the message goes,
 * as a request's reply right in it tells the client too.
 */
static void
xpc_connection_drop_message(xpc_object_t message, mach_port_t remote,
    uint64_t conversation)
{

	if (conversation != 0 && MACH_PORT_VALID(remote))
		(void)xpc_pipe_send_note(remote, XPC_PIPE_PEER_GONE_ID,
		    MACH_PORT_NULL, conversation, 0);
	xpc_release(message);
}

/* Receive one message; false when none is left or the connection ended. */
static bool
xpc_connection_receive_one(struct xpc_connection *conn)
{
	struct xpc_connection *peer, *live;
	xpc_handler_t handler;
	xpc_object_t result;
	mach_port_t remote;
	kern_return_t kr;
	uint64_t conversation, id, number;
	bool ending, first;

	/* What a cancelled listener leaves is for the next one of its name. */
	if (conn->xc_listener && atomic_load_acq_int(&conn->xc_cancelled))
		return (false);
	kr = xpc_pipe_receive(conn->xc_local_port, &remote, &result, &id);
#ifdef XPC_CONSUMER_TESTING
	op500_after_receive(conn, kr);
#endif
	if (kr == XPC_PIPE_NO_SENDERS) {
		xpc_connection_no_senders(conn, (mach_port_mscount_t)id);
		return (true);
	}
	if (kr == XPC_PIPE_PEER_GONE) {
		number = id & ~XPC_ID_NUMBERED;
		if (number != 0 && xpc_connection_is_client(conn))
			xpc_connection_drain_replies(conn, number);
		return (true);
	}
	/* On this port they are about no request. */
	if (kr == XPC_PIPE_SEND_ONCE || kr == XPC_PIPE_UNANSWERED)
		return (true);
	if (kr == XPC_PIPE_PEER_HERE) {
		if (xpc_connection_is_client(conn)) {
			number = id & ~XPC_ID_NUMBERED;
			pthread_mutex_lock(&conn->xc_pending_lock);
			if (number == conn->xc_opened)
				conn->xc_introduced = number;
			pthread_mutex_unlock(&conn->xc_pending_lock);
			xpc_connection_arm_peer_source(conn, remote, id);
		}
		if (MACH_PORT_VALID(remote))
			(void)mach_port_deallocate(mach_task_self(), remote);
		return (true);
	}
	if (kr != KERN_SUCCESS) {
		if (kr != MACH_RCV_TIMED_OUT)
			debugf("receive failed, kr=%d", kr);
		if (kr == MACH_RCV_PORT_DIED || kr == MACH_RCV_INVALID_NAME ||
		    kr == MACH_RCV_PORT_CHANGED)
			xpc_connection_cancel(conn);
		/*
		 * A message decode refused is destroyed, and one not read is
		 * taken off the queue (EMSGSIZE, ENOMEM): the next one is ours.
		 */
		return (kr == EINVAL || kr == ENOMEM || kr == EMSGSIZE);
	}
	/* The message owns its header right from here. */
	((struct xpc_object *)result)->xo_reply_port = remote;
	conversation = XPC_ID_CONVERSATION(id);
	if (atomic_load_acq_int(&conn->xc_cancelled)) {
		xpc_connection_drop_message(result, remote,
		    conn->xc_listener ? conversation : 0);
		return (false);
	}

	debugf("message=%p, id=%d, remote=<%d>", result, id, remote);

	/* A listener (Mach service or anonymous) gives its handler peers. */
	if (conn->xc_listener) {
		/*
		 * A message belongs to the live peer of its client's right and
		 * conversation. Only the first of a conversation makes a peer,
		 * and ends one that the same client had before. Any other one
		 * without a peer was sent to a peer that is gone, here or in a
		 * process before this one. An older client's messages, without a
		 * number, make a peer whenever there is none.
		 */
		first = (id & (XPC_ID_NUMBERED | XPC_ID_FIRST)) ==
		    (XPC_ID_NUMBERED | XPC_ID_FIRST);
		live = NULL;
		ending = false;
		pthread_mutex_lock(&conn->xc_lock);
		TAILQ_FOREACH(peer, &conn->xc_peers, xc_link) {
			if (remote != peer->xc_remote_port)
				continue;
			if (!atomic_load_acq_int(&peer->xc_cancelled))
				live = peer;
			else if (peer->xc_client_number == conversation)
				ending = true;
		}
		if (live != NULL && !first &&
		    live->xc_client_number == conversation) {
			xpc_connection_release_header(result);
			xpc_connection_dispatch_event(live, result, NULL, 0);
			pthread_mutex_unlock(&conn->xc_lock);
			xpc_release(result);
			return (true);
		}
		if (live != NULL && first)
			xpc_retain(live);
		pthread_mutex_unlock(&conn->xc_lock);
		if (!first && (conversation != 0 || ending)) {
			/* A peer that is ending says so itself. */
			xpc_connection_drop_message(result, remote,
			    ending ? 0 : conversation);
			return (true);
		}
		if (live != NULL && first) {
			xpc_connection_cancel(live);
			xpc_release(live);
		}

		debugf("new peer on port <%u>", remote);

		/* New peer */
		peer = xpc_connection_alloc(NULL, NULL);
		if (peer == NULL) {
			xpc_release(result);
			return (true);
		}
		peer->xc_parent = conn;
		/* The peer's own reference on the name its messages come from. */
		peer->xc_remote_port = remote;
		peer->xc_owns_remote_port = xpc_port_add_ref(remote);
		peer->xc_client_number = conversation;
		if (peer->xc_owns_remote_port)
			xpc_connection_release_header(result);
		xpc_connection_set_credentials(peer,
		    ((struct xpc_object *)result)->xo_audit_token);
		/*
		 * The new peer introduces itself: from here the client watches
		 * the peer's port, so that it is told when this process is
		 * killed, whatever is queued. In one process there is nothing to
		 * watch.
		 */
		if (conversation != 0 && peer->xc_owns_remote_port &&
		    peer->xc_remote_pid != getpid())
			peer->xc_told = xpc_pipe_send_note(remote,
			    XPC_PIPE_PEER_HERE_ID, peer->xc_local_port,
			    conversation, 0);

		/*
		 * The list holds the peer, and the peer its listener. The listener
		 * holds the peer too, until its last read below: a handler that
		 * cancels the peer, or accepts it after its client has gone, lets
		 * the peer's final event and the release of its rights, on the
		 * peer's own queues, release the list's reference first.
		 */
		xpc_retain(peer);
		xpc_retain(conn);
		pthread_mutex_lock(&conn->xc_lock);
		TAILQ_INSERT_TAIL(&conn->xc_peers, peer, xc_link);
		peer->xc_listed = true;
		peer->xc_new = true;
		handler = conn->xc_handler != NULL ?
		    (xpc_handler_t)Block_copy(conn->xc_handler) : NULL;
		pthread_mutex_unlock(&conn->xc_lock);

		/* The listener's serial receive queue targets its requested queue. */
		if (handler != NULL) {
			handler(peer);
			Block_release(handler);
		}
#ifdef XPC_CONSUMER_TESTING
		op780_after_handler(conn, peer);
#endif

		/* The listener may have been cancelled in or since its handler. */
		pthread_mutex_lock(&conn->xc_lock);
		peer->xc_new = false;
		ending = atomic_load_acq_int(&conn->xc_cancelled) != 0;
		pthread_mutex_unlock(&conn->xc_lock);
		if (ending)
			xpc_connection_cancel(peer);

		/* The peer's receive queue holds the message until it is activated. */
		if (!atomic_load_acq_int(&peer->xc_cancelled))
			xpc_connection_dispatch_event(peer, result, NULL, 0);
		xpc_release(result);
		/* The listener's reference. */
		xpc_release(peer);

	} else {
		xpc_connection_set_credentials(conn,
		    ((struct xpc_object *)result)->xo_audit_token);

		/*
		 * Replies come to their calls' reply ports; a message here is an
		 * event, whatever its ID.
		 */
		xpc_connection_dispatch_event(conn, result, NULL, 0);
		xpc_connection_arm_peer_source(conn, remote, id);
		xpc_release(result);
	}
	return (true);
}

static void
xpc_connection_recv_message(void *context)
{
	struct xpc_connection *conn;

	debugf("connection=%p", context);

	conn = context;
#ifdef XPC_CONSUMER_TESTING
	op500_before_handler(conn);
#endif
	xpc_connection_take(conn);
}

#ifdef XPC_CONSUMER_TESTING
#include "../../tests/lib/libxpc/projection.inc"
#endif
