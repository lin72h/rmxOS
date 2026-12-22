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
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <mach/mach.h>
#include <servers/bootstrap.h>
#include <bootstrap_priv.h>
#include <xpc/xpc.h>
#include <machine/atomic.h>
#include <Block.h>
#include "xpc_internal.h"
#ifdef XPC_CONSUMER_TESTING
#include "../../tests/lib/libxpc/projection.h"
#endif

#define XPC_CONNECTION_NEXT_ID(conn) (atomic_fetchadd_64(&conn->xc_last_id, 1))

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
};

enum xpc_connection_loss {
	XPC_CANCEL,
	XPC_INTERRUPT,
	XPC_RECONNECT_FAILED,
};

static void xpc_connection_recv_message(void *context);
static bool xpc_connection_arm_reply(struct xpc_connection *conn,
    struct xpc_pending_call *call);
static void xpc_connection_reply_event(void *context);
static void xpc_connection_reply_cancelled(void *context);
static bool xpc_connection_claim(struct xpc_connection *conn,
    struct xpc_pending_call *call);
static void xpc_pending_release(struct xpc_pending_call *call);
static xpc_object_t xpc_connection_drop_error(struct xpc_connection *conn);
static void xpc_connection_set_credentials(struct xpc_connection *conn,
    audit_token_t *tok);
static void xpc_connection_remote_dead(void *context);
static void xpc_connection_arm_peer_source(struct xpc_connection *conn,
    mach_port_t port);
static void xpc_connection_retire_peer_source(struct xpc_connection *conn);
static bool xpc_connection_cancel_sources(struct xpc_connection *conn);
static void xpc_connection_dispatch_event(struct xpc_connection *conn,
    xpc_object_t event, dispatch_group_t replies);
static void xpc_connection_invoke_event(void *context);
static void xpc_connection_invoke_pending(void *context);
static void xpc_connection_dispatch_pending(struct xpc_connection *conn,
    struct xpc_pending_call *call);
static void xpc_connection_interrupt(struct xpc_connection *conn);
static void xpc_connection_arm_send_source(struct xpc_connection *conn);
static bool xpc_connection_can_reconnect(struct xpc_connection *conn);
static bool xpc_connection_reconnect(struct xpc_connection *conn);
static bool xpc_connection_report_loss(struct xpc_connection *conn,
    enum xpc_connection_loss loss);
static void xpc_connection_resume_all(struct xpc_connection *conn);
static void xpc_connection_send_work(void *context);
static void xpc_connection_source_cancelled(void *context);
static bool xpc_connection_attach(struct xpc_connection *conn);
static void xpc_connection_release_sends(struct xpc_connection *conn);
static void xpc_connection_release_rights(struct xpc_connection *conn);
static void xpc_connection_release_local(mach_port_t port, bool send);
static void xpc_connection_unlist(struct xpc_connection *conn);
static dispatch_queue_t xpc_connection_reply_queue(struct xpc_connection *conn);
static bool xpc_send(xpc_connection_t xconn, xpc_object_t message, uint64_t id,
    mach_port_t reply);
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

void
xpc_connection_send_message(xpc_connection_t xconn,
    xpc_object_t message)
{
	struct xpc_connection *conn;
	struct xpc_send_context *send;
	uint64_t id;

	conn = xconn;
	if (atomic_load_acq_int(&conn->xc_cancelled))
		return;
	id = xpc_dictionary_get_uint64(message, XPC_SEQID);

	if (id == 0)
		id = XPC_CONNECTION_NEXT_ID(conn);

	send = malloc(sizeof(*send));
	if (send == NULL)
		return;
	send->xsc_connection = xpc_retain(conn);
	send->xsc_message = xpc_retain(message);
	send->xsc_id = id;
	send->xsc_call = NULL;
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
	call->xp_id = XPC_CONNECTION_NEXT_ID(conn);
	call->xp_handler = (xpc_handler_t)Block_copy(handler);
	call->xp_queue = targetq;
	if (call->xp_queue != NULL)
		dispatch_retain(call->xp_queue);
	send->xsc_connection = xpc_retain(conn);
	send->xsc_message = xpc_retain(message);
	send->xsc_id = call->xp_id;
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
	if (!xpc_connection_report_loss(conn, XPC_CANCEL))
		return;
	xpc_connection_release_sends(conn);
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

void
xpc_main(xpc_connection_handler_t handler)
{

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
 * Send one message on conn. True only when the kernel took it; a request's
 * send-once right for reply went with it then.
 */
static bool
xpc_send(xpc_connection_t xconn, xpc_object_t message, uint64_t id,
    mach_port_t reply)
{
	struct xpc_connection *conn;
	struct xpc_object *xo;
	mach_port_t local, sonce;
	kern_return_t kr;
	bool kept;

	debugf("connection=%p, message=%p, id=%d", xconn, message, id);

	conn = xconn;
	xo = message;
	/*
	 * A reply goes on its request's send-once right, which it takes out
	 * first: no later send can name it. Once used, the reply goes nowhere.
	 * An unsent right the send left ours is released here; if it is live,
	 * the kernel tells the requester. One the kernel took with a message
	 * it then refused (an endpoint it could not copy in) was destroyed
	 * there, which told the requester, and its name may already be
	 * another right's (xpc_pipe_send_reply). Either way the outcome is the
	 * requester's, not this connection's.
	 */
	if (reply == MACH_PORT_NULL && xo->xo_xpc_type == _XPC_TYPE_DICTIONARY &&
	    (xo->xo_flags & _XPC_REPLY) != 0) {
		sonce = atomic_readandclear_32(&xo->xo_reply_once);
		if (sonce == MACH_PORT_NULL)
			return (false);
		local = (xo->xo_flags & _XPC_REPLY_PEER_PORT) != 0 ?
		    conn->xc_local_port : MACH_PORT_NULL;
		if (xpc_pipe_send_reply(message, sonce, local, id, &kept) == 0)
			return (true);
		if (kept)
			(void)mach_port_deallocate(mach_task_self(), sonce);
		return (false);
	}
	if (xpc_connection_can_reconnect(conn) &&
	    atomic_load_acq_int(&conn->xc_interrupted) != 0 &&
	    !xpc_connection_reconnect(conn)) {
		(void)xpc_connection_report_loss(conn, XPC_RECONNECT_FAILED);
		return (false);
	}
	if (atomic_load_acq_int(&conn->xc_cancelled))
		return (false);
	kr = xpc_pipe_send_request(message, conn->xc_remote_port,
	    conn->xc_local_port, id, reply);

	if (kr != KERN_SUCCESS) {
		debugf("send failed, kr=%d", kr);
		if (kr == EPIPE && !xpc_connection_can_reconnect(conn))
			xpc_connection_cancel(conn);
		else
			xpc_connection_interrupt(conn);
		return (false);
	}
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
	if (!atomic_load_acq_int(&conn->xc_cancelled))
		sent = xpc_send(conn, send->xsc_message, send->xsc_id,
		    call != NULL ? call->xp_reply_port : MACH_PORT_NULL);
	if (call != NULL) {
		/*
		 * No reply can come for a request that did not go out. Cancel,
		 * interrupt and death complete their calls themselves; this is
		 * for one they leave listed.
		 */
		if (!sent && xpc_connection_claim(conn, call)) {
			dispatch_source_cancel(call->xp_reply_source);
			call->xp_response = xpc_retain(xpc_connection_drop_error(conn));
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
 * caller the one path that completes it: its reply, a send-once
 * notification, a request that did not go out, or the flush of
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
 * takes the one message the request's send-once right can bring, the reply
 * or the kernel's MACH_NOTIFY_SEND_ONCE. The source holds the connection and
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

/* The reply port's one message. Whatever it is, the source is done after it. */
static void
xpc_connection_reply_event(void *context)
{
	struct xpc_pending_call *call;
	struct xpc_connection *conn;
	xpc_object_t result, error;
	mach_port_t remote;
	uint64_t id;
	int kr;
	bool claimed;

	call = context;
	conn = call->xp_conn;
	result = NULL;
	kr = xpc_pipe_receive(call->xp_reply_port, &remote, &result, &id);
	if (kr == MACH_RCV_TIMED_OUT || kr == MACH_RCV_INTERRUPTED)
		return;
	if (kr == 0) {
		/* The reply owns the header right it came with, if any. */
		((struct xpc_object *)result)->xo_reply_port = remote;
		xpc_connection_set_credentials(conn,
		    ((struct xpc_object *)result)->xo_audit_token);
		error = NULL;
	} else {
		/*
		 * MACH_NOTIFY_SEND_ONCE, a message that is no reply, or a reply
		 * not read (xpc_pipe_receive's EMSGSIZE or ENOMEM): dropped.
		 */
		error = xpc_connection_drop_error(conn);
	}
	pthread_mutex_lock(&conn->xc_pending_lock);
	claimed = xpc_connection_claim_locked(conn, call);
	if (claimed && result != NULL && call->xp_queue == NULL)
		xpc_connection_track_reply(conn, call);
	pthread_mutex_unlock(&conn->xc_pending_lock);
	if (claimed) {
		/* Keep the message's right while the reply handler can run. */
		if (result != NULL)
			xpc_retain(result);
		call->xp_response = error != NULL ? xpc_retain(error) : result;
		xpc_connection_dispatch_pending(conn, call);
		/* Queue the reply before reporting a dead header port. */
		if (result != NULL) {
			xpc_connection_arm_peer_source(conn, remote);
			xpc_release(result);
		}
	} else if (result != NULL)
		xpc_release(result);
	dispatch_source_cancel(call->xp_reply_source);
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

static void
xpc_connection_complete_pending(struct xpc_connection *conn,
    struct xpc_pending_head *pending, xpc_object_t error)
{
	struct xpc_pending_call *call;

	while ((call = TAILQ_FIRST(pending)) != NULL) {
		TAILQ_REMOVE(pending, call, xp_link);
		/* A reply or notification that comes now finds the call taken. */
		dispatch_source_cancel(call->xp_reply_source);
		call->xp_response = xpc_retain(error);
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
		/* The final event: drop the handler and leave the listener. */
		pthread_mutex_lock(&conn->xc_lock);
		handler = conn->xc_handler;
		conn->xc_handler = NULL;
		pthread_mutex_unlock(&conn->xc_lock);
		if (handler != NULL)
			Block_release(handler);
		xpc_connection_unlist(conn);
	}
	/* A message's header right goes with its last reference. */
	xpc_release(event->xec_event);
	xpc_release(event->xec_connection);
	free(event);
}

static void
xpc_connection_dispatch_event(struct xpc_connection *conn, xpc_object_t event,
    dispatch_group_t replies)
{
	struct xpc_event_context *delivery;

	/* Held on the receive queue until activation; the handler is read then. */
	delivery = malloc(sizeof(*delivery));
	if (delivery == NULL)
		return;
	delivery->xec_connection = xpc_retain(conn);
	delivery->xec_event = xpc_retain(event);
	if (replies != NULL)
		dispatch_group_notify_f(replies, conn->xc_recv_queue, delivery,
		    xpc_connection_invoke_event);
	else
		dispatch_async_f(conn->xc_recv_queue, delivery,
		    xpc_connection_invoke_event);
}

static bool
xpc_connection_report_loss(struct xpc_connection *conn,
    enum xpc_connection_loss loss)
{
	struct xpc_pending_head pending;
	dispatch_group_t active, sealed, replies;
	xpc_object_t error;

	active = sealed = NULL;
	pthread_mutex_lock(&conn->xc_pending_lock);
	if (atomic_load_acq_int(&conn->xc_cancelled) ||
	    (loss == XPC_INTERRUPT &&
	    atomic_load_acq_int(&conn->xc_interrupted))) {
		pthread_mutex_unlock(&conn->xc_pending_lock);
		return (false);
	}

	if (loss == XPC_CANCEL) {
		atomic_store_rel_int(&conn->xc_cancelled, 1);
		error = XPC_ERROR_CONNECTION_INVALID;
		active = conn->xc_reply_group;
		sealed = conn->xc_interrupted_replies;
		replies = conn->xc_all_replies;
		conn->xc_reply_group = NULL;
		conn->xc_interrupted_replies = NULL;
		conn->xc_all_replies = NULL;
	} else {
		error = XPC_ERROR_CONNECTION_INTERRUPTED;
		if (loss == XPC_INTERRUPT) {
			conn->xc_interrupted_replies = conn->xc_reply_group;
			conn->xc_reply_group = NULL;
			atomic_store_rel_int(&conn->xc_interrupted, 1);
		}
		/* Lookup failure still belongs to the interrupted generation. */
		replies = conn->xc_interrupted_replies;
		if (replies != NULL)
			dispatch_retain(replies);
	}
	xpc_connection_take_pending(conn, &pending);
	pthread_mutex_unlock(&conn->xc_pending_lock);

	if (active != NULL)
		dispatch_release(active);
	if (sealed != NULL)
		dispatch_release(sealed);
	xpc_connection_complete_pending(conn, &pending, error);
	xpc_connection_dispatch_event(conn, error, replies);
	if (replies != NULL)
		dispatch_release(replies);
	return (true);
}

static void
xpc_connection_interrupt(struct xpc_connection *conn)
{

	(void)xpc_connection_report_loss(conn, XPC_INTERRUPT);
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

/* After its final event a peer leaves its listener's list. */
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
	    XPC_ERROR_CONNECTION_INVALID);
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

static void
xpc_connection_remote_dead(void *context)
{
	struct xpc_connection *conn = context;

	if (xpc_connection_can_reconnect(conn))
		xpc_connection_interrupt(conn);
	else
		xpc_connection_cancel(conn);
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
		bool current, reconnectable;
		pthread_mutex_lock(&conn->xc_remote_lock);
		current = conn->xc_send_source == source &&
		    conn->xc_remote_port == port && !atomic_load_acq_int(&conn->xc_cancelled);
		reconnectable = xpc_connection_can_reconnect(conn);
		if (current && reconnectable)
			xpc_connection_interrupt(conn);
		pthread_mutex_unlock(&conn->xc_remote_lock);
		/* Cancellation takes this lock itself. Peers are never replaced. */
		if (current && !reconnectable)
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

static bool
xpc_connection_reconnect(struct xpc_connection *conn)
{
	mach_port_t replacement, old_port;
	dispatch_source_t replacement_source, old_source;
	dispatch_group_t replies;
	kern_return_t kr;

	if (atomic_load_acq_int(&conn->xc_cancelled) || conn->xc_sources_cancelled)
		return (false);
#ifdef XPC_CONSUMER_TESTING
	kr = op502_lookup(bootstrap_port, conn->xc_name, &replacement);
#else
	kr = bootstrap_look_up(bootstrap_port, conn->xc_name, &replacement);
#endif
	if (kr != KERN_SUCCESS)
		return (false);
	pthread_mutex_lock(&conn->xc_remote_lock);
	pthread_mutex_lock(&conn->xc_pending_lock);
	if (atomic_load_acq_int(&conn->xc_cancelled) || conn->xc_sources_cancelled) {
		pthread_mutex_unlock(&conn->xc_pending_lock);
		pthread_mutex_unlock(&conn->xc_remote_lock);
		(void)mach_port_deallocate(mach_task_self(), replacement);
		return (false);
	}
	replacement_source = xpc_connection_send_source(conn, replacement);
	if (replacement_source == NULL) {
		pthread_mutex_unlock(&conn->xc_pending_lock);
		pthread_mutex_unlock(&conn->xc_remote_lock);
		(void)mach_port_deallocate(mach_task_self(), replacement);
		return (false);
	}
	old_source = conn->xc_send_source;
	old_port = conn->xc_remote_port;
	xpc_connection_retire_peer_source(conn);
	conn->xc_remote_pid = 0;
	conn->xc_remote_port = replacement;
	conn->xc_send_source = replacement_source;
	replies = conn->xc_interrupted_replies;
	conn->xc_interrupted_replies = NULL;
	atomic_store_rel_int(&conn->xc_interrupted, 0);
	pthread_mutex_unlock(&conn->xc_pending_lock);
	if (replies != NULL)
		dispatch_release(replies);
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

static void
xpc_connection_arm_peer_source(struct xpc_connection *conn, mach_port_t port)
{
	dispatch_source_t source;
	mach_port_type_t type;

	if (port == MACH_PORT_NULL || conn->xc_listener || conn->xc_parent != NULL)
		return;
	pthread_mutex_lock(&conn->xc_remote_lock);
	if (conn->xc_peer_port != MACH_PORT_NULL ||
	    atomic_load_acq_int(&conn->xc_cancelled) ||
	    atomic_load_acq_int(&conn->xc_interrupted) ||
	    conn->xc_sources_cancelled)
		goto out;
	if (port == MACH_PORT_DEAD) {
		/* Copyout can report death without installing a name. */
		if (conn->xc_remote_pid != getpid()) {
			conn->xc_peer_port = port;
			xpc_connection_interrupt(conn);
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
	dispatch_set_context(source, conn);
	dispatch_source_set_event_handler(source, ^{
		pthread_mutex_lock(&conn->xc_remote_lock);
		if (conn->xc_peer_source == source && conn->xc_peer_port == port &&
		    !atomic_load_acq_int(&conn->xc_cancelled))
			xpc_connection_interrupt(conn);
		pthread_mutex_unlock(&conn->xc_remote_lock);
	});
	dispatch_resume(source);
out:
	pthread_mutex_unlock(&conn->xc_remote_lock);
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

/* Receive one message; false when none is left or the connection ended. */
static bool
xpc_connection_receive_one(struct xpc_connection *conn)
{
	struct xpc_connection *peer;
	xpc_handler_t handler;
	xpc_object_t result;
	mach_port_t remote;
	kern_return_t kr;
	uint64_t id;

	kr = xpc_pipe_receive(conn->xc_local_port, &remote, &result, &id);
#ifdef XPC_CONSUMER_TESTING
	op500_after_receive(conn, kr);
#endif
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
	if (atomic_load_acq_int(&conn->xc_cancelled)) {
		xpc_release(result);
		return (false);
	}

	debugf("message=%p, id=%d, remote=<%d>", result, id, remote);

	/* A listener (Mach service or anonymous) gives its handler peers. */
	if (conn->xc_listener) {
		pthread_mutex_lock(&conn->xc_lock);
		TAILQ_FOREACH(peer, &conn->xc_peers, xc_link) {
			if (remote == peer->xc_remote_port) {
				if (!atomic_load_acq_int(&peer->xc_cancelled))
					xpc_connection_dispatch_event(peer, result,
					    NULL);
				pthread_mutex_unlock(&conn->xc_lock);
				xpc_release(result);
				return (true);
			}
		}
		pthread_mutex_unlock(&conn->xc_lock);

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
		xpc_connection_set_credentials(peer,
		    ((struct xpc_object *)result)->xo_audit_token);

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

		/* The peer's receive queue holds the message until it is activated. */
		if (!atomic_load_acq_int(&peer->xc_cancelled))
			xpc_connection_dispatch_event(peer, result, NULL);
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
		xpc_connection_dispatch_event(conn, result, NULL);
		xpc_connection_arm_peer_source(conn, remote);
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
	/*
	 * One source event can stand for several queued messages, and a full
	 * queue takes no new message to raise another: receive until empty.
	 */
	while (xpc_connection_receive_one(conn))
		;
}

#ifdef XPC_CONSUMER_TESTING
#include "../../tests/lib/libxpc/projection.inc"
#endif
