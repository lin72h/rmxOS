/* Private field projection only. */
unsigned op500_local(struct xpc_connection *c) { return c->xc_local_port; }
int op736_audit_pid(struct xpc_object *o) { return o->xo_audit_token ? o->xo_audit_token->val[5] : -1; }
int op736_pipe_receive(unsigned p, unsigned *r, xpc_object_t *o, uint64_t *id) { return xpc_pipe_receive(p, r, o, id); }
void op500_remote(struct xpc_connection *c,unsigned p) { c->xc_remote_port=p; c->xc_owns_remote_port=true; }
unsigned op500_cancel_count(struct xpc_connection *c) { return c->xc_source_cancel_count; }
unsigned op500_cancelled(struct xpc_connection *c) { return c->xc_cancelled; }
void *op500_send_queue(struct xpc_connection *c) { return c->xc_send_queue; }
void *op500_recv_queue(struct xpc_connection *c) { return c->xc_recv_queue; }
int op500_pipe_send(xpc_object_t o,unsigned dst,unsigned local,uint64_t id) { return xpc_pipe_send(o,dst,local,id); }
unsigned op502_interrupted(struct xpc_connection *c) { unsigned r; pthread_mutex_lock(&c->xc_pending_lock); r = c->xc_over != 0 && c->xc_over >= c->xc_opened; pthread_mutex_unlock(&c->xc_pending_lock); return r; }
void op502_peer(struct xpc_connection *c) { c->xc_parent=c; }
unsigned op922_peer_port(struct xpc_connection *c) { mach_port_t p; pthread_mutex_lock(&c->xc_remote_lock); p=c->xc_peer_port; pthread_mutex_unlock(&c->xc_remote_lock); return p; }
int op507_remote_pid(struct xpc_connection *c) { int p; pthread_mutex_lock(&c->xc_remote_lock); p=c->xc_remote_pid; pthread_mutex_unlock(&c->xc_remote_lock); return p; }
/* xpc_connection_create(NULL) makes a listener; xpc_receive.zig projects its own remote into an ordinary one. */
void op751_ordinary(struct xpc_connection *c) { c->xc_listener=false; }
/*
 * op-757: a fixture server's reply on a received request's send-once right.
 * Its replies carry no endpoint, so no descriptor can fail at the kernel's
 * body stage: nonzero leaves the right with the caller (op-813).
 */
int op757_pipe_reply(xpc_object_t o,unsigned sonce,uint64_t id) { bool kept; return xpc_pipe_send_reply(o,sonce,MACH_PORT_NULL,id,&kept); }
int op922_pipe_reply(xpc_object_t o,unsigned sonce,unsigned local,uint64_t id) { bool kept; return xpc_pipe_send_reply(o,sonce,local,id,&kept); }
