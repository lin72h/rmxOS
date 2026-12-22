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
#include <mach/mach.h>
#include <machine/atomic.h>
#include <xpc/launchd.h>
#include "xpc_internal.h"
#include <assert.h>
#include <errno.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>

#define NVLIST_XPC_TYPE		"__XPC_TYPE"

static void xpc2nv_primitive(nvlist_t *nv, const char *key, xpc_object_t value,
    struct xpc_port_table *ports);
static void nvlist_add_xpc_double(nvlist_t *nv, const char *key, double value);
static double nvlist_get_xpc_double(const nvlist_t *nv, const char *key);

__private_extern__ void
nv_release_entry(nvlist_t *nv, const char *key)
{
	xpc_object_t tmp;

	if (nvlist_exists_type(nv, key, NV_TYPE_PTR)) {
		tmp = (void *)nvlist_take_number(nv, key);
		xpc_release(tmp);
	}
}

/*
 * The endpoint and file entries of nv, at any depth nv2xpc reads, as a bit
 * per index in *endpoints and *fds: false for an index at or over its kind's
 * cap, or named twice. Each kind has its own indices.
 */
static bool
nv_slots_walk(const nvlist_t *nv, uint64_t *endpoints, uint64_t *fds)
{
	void *cookiep;
	const char *key;
	uint64_t index;
	uint64_t *seen;
	int type;

	cookiep = NULL;
	while ((key = nvlist_next(nv, &type, &cookiep)) != NULL) {
		switch (type) {
		case NV_TYPE_ENDPOINT:
		case NV_TYPE_FD_INDEX:
			index = nvpair_get_number(cookiep);
			seen = type == NV_TYPE_ENDPOINT ? endpoints : fds;
			if (index >= (type == NV_TYPE_ENDPOINT ?
			    XPC_MAX_ENDPOINTS : XPC_MAX_FDS) ||
			    (*seen & (1ULL << index)) != 0)
				return (false);
			*seen |= 1ULL << index;
			break;

		case NV_TYPE_NVLIST_ARRAY:
			if (!nv_slots_walk(nvlist_get_nvlist_array(nv, key),
			    endpoints, fds))
				return (false);
			break;

		case NV_TYPE_NVLIST_DICTIONARY:
			if (!nv_slots_walk(nvlist_get_nvlist_dictionary(nv, key),
			    endpoints, fds))
				return (false);
			break;
		}
	}
	return (true);
}

/*
 * The decoder's check, before any object owns a right or a file: a received
 * list names its message's endpoint descriptors as indices 0 to E-1 and its
 * file descriptors as 0 to F-1, each once, and E + F is count, the message's
 * descriptors after a request's send-once right. So each received right and
 * file has exactly one owner. ports gets E and F: the first E descriptors
 * are the endpoints', the F after them the files'.
 */
__private_extern__ bool
nv_slots_valid(const nvlist_t *nv, size_t count, struct xpc_port_table *ports)
{
	uint64_t endpoints, fds;

	endpoints = 0;
	fds = 0;
	if (!nv_slots_walk(nv, &endpoints, &fds) ||
	    (endpoints & (endpoints + 1)) != 0 || (fds & (fds + 1)) != 0)
		return (false);
	ports->xpt_count = __builtin_popcountll(endpoints);
	ports->xpt_fd_count = __builtin_popcountll(fds);
	return (ports->xpt_count + ports->xpt_fd_count == count);
}

/*
 * The endpoint at a list entry: an object that owns the send right received
 * at its index. A name that is no right (null, or a port that died in
 * transit) makes an endpoint without a port, which a connection reports as
 * invalid. The name is the object's from here, or is released here when no
 * object can be made; an index the decoder did not check is left untaken.
 */
static struct xpc_object *
nv2xpc_endpoint(const nvpair_t *nvp, struct xpc_port_table *ports)
{
	struct xpc_object *xo;
	uint64_t index;
	xpc_u val;

	index = nvpair_get_number(nvp);
	if (ports == NULL || index >= ports->xpt_count ||
	    (ports->xpt_taken & (1ULL << index)) != 0)
		return (NULL);
	ports->xpt_taken |= 1ULL << index;
	/* All 64 bits: the description reads the union whole. */
	memset(&val, 0, sizeof(val));
	if (MACH_PORT_VALID(ports->xpt_names[index]))
		val.port = ports->xpt_names[index];
	xo = _xpc_prim_create_flags(_XPC_TYPE_ENDPOINT, val, 0, _XPC_OWNS_PORT);
	if (xo == NULL && val.port != MACH_PORT_NULL)
		(void)mach_port_deallocate(mach_task_self(), val.port);
	return (xo);
}

/*
 * The file at a list entry: an fd object that owns the descriptor received
 * at its index among the message's file descriptors, which the decoder has
 * made close-on-exec. The descriptor is the object's from here (ports marks
 * it -1); when no object can be made it stays in ports, and the decoder
 * closes it.
 */
static struct xpc_object *
nv2xpc_fd(const nvpair_t *nvp, struct xpc_port_table *ports)
{
	struct xpc_object *xo;
	uint64_t index;
	xpc_u val;

	index = nvpair_get_number(nvp);
	if (ports == NULL || index >= ports->xpt_fd_count ||
	    ports->xpt_fds[index] < 0)
		return (NULL);
	memset(&val, 0, sizeof(val));
	val.fd = ports->xpt_fds[index];
	xo = _xpc_prim_create(_XPC_TYPE_FD, val, 1);
	if (xo != NULL)
		ports->xpt_fds[index] = -1;
	return (xo);
}

/*
 * The objects of a list. Its endpoint entries take their rights from ports
 * (nv2xpc_endpoint) and its file entries their descriptors (nv2xpc_fd); NULL
 * when the list's own object cannot be made.
 */
__private_extern__ struct xpc_object *
nv2xpc(const nvlist_t *nv, struct xpc_port_table *ports)
{
	struct xpc_object *xo, *xotmp;
	void *cookiep;
	const char *key;
	int type;
	xpc_u val;
	size_t size;
	const nvlist_t *nvtmp;

	assert(nvlist_type(nv) == NV_TYPE_NVLIST_DICTIONARY ||
	    nvlist_type(nv) == NV_TYPE_NVLIST_ARRAY);

	if (nvlist_type(nv) == NV_TYPE_NVLIST_DICTIONARY)
		xo = xpc_dictionary_create(NULL, NULL, 0);
	else
		xo = xpc_array_create(NULL, 0);
	if (xo == NULL)
		return (NULL);

	cookiep = NULL;
	while ((key = nvlist_next(nv, &type, &cookiep)) != NULL) {
		xotmp = NULL;

		switch (type) {
		case NV_TYPE_NULL:
			xotmp = xpc_null_create();
			break;

		case NV_TYPE_BOOL:
			val.b = nvlist_get_bool(nv, key);
			xotmp = xpc_bool_create(val.b);
			break;

		case NV_TYPE_STRING:
			val.str = nvlist_get_string(nv, key);
			xotmp = xpc_string_create(val.str);
			break;

		case NV_TYPE_INT64:
			val.i = nvlist_get_int64(nv, key);
			xotmp = xpc_int64_create(val.i);
			break;

		case NV_TYPE_UINT64:
			val.ui = nvlist_get_uint64(nv, key);
			xotmp = xpc_uint64_create(val.ui);
			break;

		case NV_TYPE_DOUBLE:
			xotmp = xpc_double_create(nvlist_get_xpc_double(nv, key));
			break;

		case NV_TYPE_DATE:
			xotmp = xpc_date_create(nvlist_get_date(nv, key));
			break;

		case NV_TYPE_DESCRIPTOR:
			xotmp = xpc_fd_create(nvlist_get_descriptor(nv, key));
			break;

		case NV_TYPE_PTR:
			break;

		case NV_TYPE_ENDPOINT:
			xotmp = nv2xpc_endpoint(cookiep, ports);
			break;

		case NV_TYPE_FD_INDEX:
			xotmp = nv2xpc_fd(cookiep, ports);
			break;

		case NV_TYPE_BINARY:
			val.ptr = (uintptr_t)nvlist_get_binary(nv, key,
			    &size);
			xotmp = xpc_data_create((const void *)val.ptr, size);
			break;

		case NV_TYPE_UUID:
			memcpy(&val.uuid, nvlist_get_uuid(nv, key),
			    sizeof(uuid_t));
			xotmp = _xpc_prim_create(_XPC_TYPE_UUID, val, 0);
			break;

		case NV_TYPE_NVLIST_ARRAY:
			nvtmp = nvlist_get_nvlist_array(nv, key);
			xotmp = nv2xpc(nvtmp, ports);
			break;

		case NV_TYPE_NVLIST_DICTIONARY:
			nvtmp = nvlist_get_nvlist_dictionary(nv, key);
			xotmp = nv2xpc(nvtmp, ports);
			break;
		}

		if (xotmp) {
			if (nvlist_type(nv) == NV_TYPE_NVLIST_DICTIONARY)
				xpc_dictionary_set_value(xo, key, xotmp);

			if (nvlist_type(nv) == NV_TYPE_NVLIST_ARRAY)
				xpc_array_append_value(xo, xotmp);
			xpc_release(xotmp);
		}
	}

	return (xo);
}

/*
 * The message cannot be sent, and this is why: the first reason stays, for the
 * one line that the sender logs (xpc_pipe_send_msg).
 */
static void xpc2nv_refuse(struct xpc_port_table *ports, const char *fmt, ...)
    __printflike(2, 3);

static void
xpc2nv_refuse(struct xpc_port_table *ports, const char *fmt, ...)
{
	va_list ap;

	if (ports->xpt_refused[0] != '\0')
		return;
	va_start(ap, fmt);
	(void)vsnprintf(ports->xpt_refused, sizeof(ports->xpt_refused), fmt,
	    ap);
	va_end(ap);
}

/*
 * A nested dictionary or array: the parent takes the list xpc2nv made for it.
 * nvlist_add_nvlist_* would add a clone (nvpair_createv_nvlist_type) and leave
 * this list, and every copy in it, behind. A parent already in error does not
 * take it (nvlist_movev_* frees only a list with a parent), so it goes here.
 * A list in error makes its parent one: a packed list has none at any depth.
 */
static void
xpc2nv_nested(nvlist_t *nv, const char *key, struct xpc_object *xo,
    struct xpc_port_table *ports)
{
	nvlist_t *child;

	child = xpc2nv(xo, ports);
	if (child == NULL)
		return;
	if (nvlist_error(child) != 0)
		nvlist_set_error(nv, nvlist_error(child));
	if (nvlist_error(nv) != 0) {
		nvlist_destroy(child);
		return;
	}
	if (xo->xo_xpc_type == _XPC_TYPE_DICTIONARY)
		nvlist_move_nvlist_dictionary(nv, key, child);
	else
		nvlist_move_nvlist_array(nv, key, child);
}

/*
 * An endpoint: its name goes as the message's next endpoint descriptor
 * (xpc_pipe_send_msg), and the list holds that descriptor's index among the
 * endpoints. Every endpoint is counted; a message with more than
 * XPC_MAX_ENDPOINTS is refused by its sender, so only those that fit are kept.
 */
static void
xpc2nv_endpoint(nvlist_t *nv, const char *key, struct xpc_object *xo,
    struct xpc_port_table *ports)
{
	size_t index;

	index = ports->xpt_count++;
	if (index < XPC_MAX_ENDPOINTS)
		ports->xpt_names[index] = xo->xo_port;
	nvlist_add_endpoint(nv, key, (int)index);
}

/*
 * A file: the object's descriptor goes as the message's next file
 * descriptor, after every endpoint's (xpc_pipe_send_msg), and the list holds
 * its index among the files as an NV_TYPE_FD_INDEX entry. Every file is
 * counted; a message with more than XPC_MAX_FDS is refused by its sender, so
 * only those that fit are kept. The descriptor stays the object's: the send
 * copies the file.
 */
static void
xpc2nv_fd(nvlist_t *nv, const char *key, struct xpc_object *xo,
    struct xpc_port_table *ports)
{
	nvpair_t *nvp;
	size_t index;

	index = ports->xpt_fd_count++;
	if (index >= XPC_MAX_FDS || nvlist_error(nv) != 0)
		return;
	ports->xpt_fds[index] = xo->xo_fd;
	nvp = nvpair_create_number_type(key, index, NV_TYPE_FD_INDEX);
	if (nvp == NULL)
		nvlist_set_error(nv, errno != 0 ? errno : ENOMEM);
	else
		nvlist_move_nvpair(nv, nvp);
}

static void
xpc2nv_primitive(nvlist_t *nv, const char *key, xpc_object_t value,
    struct xpc_port_table *ports)
{
	struct xpc_object *xotmp = value;

	if (strlen(key) >= NV_NAME_MAX) {
		xpc2nv_refuse(ports, "a key of %zu bytes is over the cap of %u bytes",
		    strlen(key), (unsigned)NV_NAME_MAX - 1);
		return;
	}
	switch (xotmp->xo_xpc_type) {
	case _XPC_TYPE_DICTIONARY:
	case _XPC_TYPE_ARRAY:
		xpc2nv_nested(nv, key, xotmp, ports);
		break;

	case _XPC_TYPE_NULL:
		nvlist_add_null(nv, key);
		break;

	case _XPC_TYPE_BOOL:
		nvlist_add_bool(nv, key, xpc_bool_get_value(xotmp));
		break;

	case _XPC_TYPE_ENDPOINT:
		xpc2nv_endpoint(nv, key, xotmp, ports);
		break;

	case _XPC_TYPE_INT64:
		nvlist_add_int64(nv, key, xpc_int64_get_value(xotmp));
		break;

	case _XPC_TYPE_UINT64:
		nvlist_add_uint64(nv, key,  xpc_uint64_get_value(xotmp));
		break;

	case _XPC_TYPE_DATE:
		nvlist_add_date(nv, key, xpc_date_get_value(xotmp));
		break;

	case _XPC_TYPE_DATA:
		nvlist_add_binary(nv, key,
		    xpc_data_get_bytes_ptr(xotmp),
		    xpc_data_get_length(xotmp));
		break;

	case _XPC_TYPE_STRING:
		nvlist_add_string(nv, key,
		    xpc_string_get_string_ptr(xotmp));
		break;

	case _XPC_TYPE_UUID:
		nvlist_add_uuid(nv, key, (uuid_t*)xpc_uuid_get_bytes(xotmp));
		break;

	case _XPC_TYPE_FD:
		xpc2nv_fd(nv, key, xotmp, ports);
		break;

	case _XPC_TYPE_DOUBLE:
		nvlist_add_xpc_double(nv, key, xpc_double_get_value(xotmp));
		break;

	default:
		/* A connection, an error, shared memory: no wire form. */
		xpc2nv_refuse(ports, "a value of type %s cannot be sent",
		    _xpc_get_type_name(xotmp));
		break;
	}	
}

static void
nvlist_add_xpc_double(nvlist_t *nv, const char *key, double value)
{
	nvpair_t *nvp;
	uint64_t bits;

	memcpy(&bits, &value, sizeof(bits));
	nvp = nvpair_create_number_type(key, bits, NV_TYPE_DOUBLE);
	if (nvp == NULL)
		nvlist_set_error(nv, errno != 0 ? errno : ENOMEM);
	else
		nvlist_move_nvpair(nv, nvp);
}

static double
nvlist_get_xpc_double(const nvlist_t *nv, const char *key)
{
	const nvpair_t *nvp;
	uint64_t bits;
	double value;

	nvp = nvlist_get_nvpair(nv, key);
	if (nvp == NULL || nvpair_type(nvp) != NV_TYPE_DOUBLE)
		return (NAN);

	bits = nvpair_get_number(nvp);
	memcpy(&value, &bits, sizeof(value));
	return (value);
}

/*
 * The list of a dictionary or array. Endpoints and files at any depth are
 * recorded in their own walk order in ports, which the caller starts empty.
 * With a reason in xpt_refused, what is returned is not the whole message.
 */
__private_extern__ nvlist_t *
xpc2nv(struct xpc_object *xo, struct xpc_port_table *ports)
{
	nvlist_t *nv;
	struct xpc_object *xotmp;

	/* Before the call for a level too many; a dictionary can hold itself. */
	if (ports->xpt_depth == NV_MAX_DEPTH) {
		xpc2nv_refuse(ports,
		    "dictionaries and arrays more than %u deep in one another",
		    (unsigned)NV_MAX_DEPTH);
		return (NULL);
	}
	ports->xpt_depth++;
	if (xo->xo_xpc_type == _XPC_TYPE_DICTIONARY) {
		nv = nvlist_create_dictionary(0);
		xpc_dictionary_apply(xo, ^(const char *k, xpc_object_t v) {
			xpc2nv_primitive(nv, k, v, ports);
			return ((bool)(ports->xpt_refused[0] == '\0'));
		});
	}

	if (xo->xo_xpc_type == _XPC_TYPE_ARRAY) {
		char *key;
		nv = nvlist_create_array(0);
		xpc_array_apply(xo, ^(size_t index, xpc_object_t v) {
			asprintf(&key, "%ld", index);
			xpc2nv_primitive(nv, key, v, ports);
			free(key);
			return ((bool)(ports->xpt_refused[0] == '\0'));
		});
	}
	ports->xpt_depth--;

	return (nv);
}

xpc_object_t
xpc_dictionary_create(const char * const *keys, const xpc_object_t *values,
    size_t count)
{
	struct xpc_object *xo;
	size_t i;
	xpc_u val;

	/* set_value counts each key it adds; a NULL value adds none. */
	xo = _xpc_prim_create(_XPC_TYPE_DICTIONARY, val, 0);
	if (xo == NULL)
		return (NULL);

	for (i = 0; i < count; i++)
		xpc_dictionary_set_value(xo, keys[i], values[i]);

	return (xo);
}

xpc_object_t
xpc_dictionary_create_empty(void)
{

	return (xpc_dictionary_create(NULL, NULL, 0));
}

xpc_object_t
xpc_dictionary_create_reply(xpc_object_t original)
{
	struct xpc_object *xo, *xo_orig;
	uint64_t id;

	xo_orig = original;
	if (xo_orig->xo_xpc_type != _XPC_TYPE_DICTIONARY ||
	    (xo_orig->xo_flags & _XPC_FROM_WIRE) == 0)
		return (NULL);

	id = xpc_dictionary_get_uint64(original, XPC_SEQID);
	if (id == 0)
		return (NULL);

	xo_orig->xo_flags &= ~_XPC_FROM_WIRE;
	xo = xpc_dictionary_create(NULL, NULL, 0);
	if (xo == NULL)
		return (NULL);
	xpc_dictionary_set_uint64(xo, XPC_SEQID, id);
	/*
	 * The reply takes the request's send-once right, once: a second reply
	 * to the same request finds none. A request sent without one (no reply
	 * expected) gives a reply that goes to the peer, as before.
	 */
	xo->xo_reply_once = atomic_readandclear_32(&xo_orig->xo_reply_once);
	if (xo->xo_reply_once != MACH_PORT_NULL)
		xo->xo_flags |= _XPC_REPLY |
		    (xo_orig->xo_flags & _XPC_REPLY_PEER_PORT);
	return (xo);
}

void
xpc_dictionary_get_audit_token(xpc_object_t xdict, audit_token_t *token)
{
	struct xpc_object *xo;

	xo = xdict;
	if (xo->xo_audit_token != NULL)
		memcpy(token, xo->xo_audit_token, sizeof(*token));
}
void
xpc_dictionary_set_mach_recv(xpc_object_t xdict, const char *key, mach_port_t port)
{
	struct xpc_object *xo = xdict;
	struct xpc_object *xotmp;
	xpc_u val;

	val.port = port;
	xotmp = _xpc_prim_create(_XPC_TYPE_ENDPOINT, val, 0);

	xpc_dictionary_set_value(xdict, key, xotmp);
}

void
xpc_dictionary_set_mach_send(xpc_object_t xdict, const char *key, mach_port_t port)
{
	struct xpc_object *xotmp;
	xpc_u val;

	val.port = port;
	xotmp = _xpc_prim_create(_XPC_TYPE_ENDPOINT, val, 0);
	if (xotmp == NULL)
		return;

	xpc_dictionary_set_value(xdict, key, xotmp);
	xpc_release(xotmp);
}

mach_port_t
xpc_dictionary_copy_mach_send(xpc_object_t xdict, const char *key)
{
	struct xpc_object *xo;
	const struct xpc_object *xotmp;

#if 0
	xo = xdict;
	if (nvlist_exists_type(xo->xo_nv, key, NV_TYPE_ENDPOINT))
		return (nvlist_get_number(xo->xo_nv, key));
	else if (nvlist_exists_binary(xo->xo_nv, key)) {
		xotmp = (void *)nvlist_get_number(xo->xo_nv, key);
		return (xotmp->xo_uint);
	}
	return (0);
#endif
}

void
xpc_dictionary_set_value(xpc_object_t xdict, const char *key, xpc_object_t value)
{
	struct xpc_object *xo, *xotmp;
	struct xpc_dict_head *head;
	struct xpc_dict_pair *pair;

	xo = xdict;
	head = &xo->xo_dict;

	/* The pair owns a copy of the key and a reference to the value. */
	TAILQ_FOREACH(pair, head, xo_link) {
		if (!strcmp(pair->key, key)) {
			xotmp = pair->value;
			if (value == NULL) {
				TAILQ_REMOVE(head, pair, xo_link);
				free(__DECONST(char *, pair->key));
				free(pair);
				xo->xo_size--;
			} else
				pair->value = xpc_retain(value);
			xpc_release(xotmp);
			return;
		}
	}

	/* A NULL value for an absent key changes nothing. */
	if (value == NULL)
		return;
	if ((pair = malloc(sizeof(struct xpc_dict_pair))) == NULL)
		return;
	if ((pair->key = strdup(key)) == NULL) {
		free(pair);
		return;
	}
	pair->value = xpc_retain(value);
	TAILQ_INSERT_TAIL(&xo->xo_dict, pair, xo_link);
	xo->xo_size++;
}

xpc_object_t
xpc_dictionary_get_value(xpc_object_t xdict, const char *key)
{
	struct xpc_object *xo;
	struct xpc_dict_head *head;
	struct xpc_dict_pair *pair;

	xo = xdict;
	head = &xo->xo_dict;

	TAILQ_FOREACH(pair, head, xo_link) {
		if (!strcmp(pair->key, key))
			return (pair->value);
	}

	return (NULL);
}

/* Borrowed (+0), as xpc_dictionary_get_value. */
xpc_object_t
xpc_dictionary_get_dictionary(xpc_object_t xdict, const char *key)
{
	struct xpc_object *xo;

	xo = xpc_dictionary_get_value(xdict, key);
	if (xo == NULL || xo->xo_xpc_type != _XPC_TYPE_DICTIONARY)
		return (NULL);
	return (xo);
}

size_t
xpc_dictionary_get_count(xpc_object_t xdict)
{
	struct xpc_object *xo;

	xo = xdict;
	return (xo->xo_size);
}

void
xpc_dictionary_set_bool(xpc_object_t xdict, const char *key, bool value)
{;
	struct xpc_object *xo, *xotmp;

	xo = xdict;
	xotmp = xpc_bool_create(value);
	if (xotmp == NULL)
		return;
	xpc_dictionary_set_value(xdict, key, xotmp);
	xpc_release(xotmp);
}

void
xpc_dictionary_set_int64(xpc_object_t xdict, const char *key, int64_t value)
{
	struct xpc_object *xo, *xotmp;

	xo = xdict;
	xotmp = xpc_int64_create(value);
	if (xotmp == NULL)
		return;
	xpc_dictionary_set_value(xdict, key, xotmp);
	xpc_release(xotmp);
}

void
xpc_dictionary_set_uint64(xpc_object_t xdict, const char *key, uint64_t value)
{
	struct xpc_object *xo, *xotmp;

	xo = xdict;
	xotmp = xpc_uint64_create(value);
	if (xotmp == NULL)
		return;
	xpc_dictionary_set_value(xdict, key, xotmp);
	xpc_release(xotmp);
}

void
xpc_dictionary_set_double(xpc_object_t xdict, const char *key, double value)
{
	struct xpc_object *xo, *xotmp;

	xo = xdict;
	xotmp = xpc_double_create(value);
	if (xotmp == NULL)
		return;
	xpc_dictionary_set_value(xdict, key, xotmp);
	xpc_release(xotmp);
}

void
xpc_dictionary_set_date(xpc_object_t xdict, const char *key, int64_t value)
{
	struct xpc_object *xo, *xotmp;

	xo = xdict;
	xotmp = xpc_date_create(value);
	if (xotmp == NULL)
		return;
	xpc_dictionary_set_value(xdict, key, xotmp);
	xpc_release(xotmp);
}

void
xpc_dictionary_set_data(xpc_object_t xdict, const char *key,
    const void *bytes, size_t length)
{
	struct xpc_object *xo, *xotmp;

	xo = xdict;
	xotmp = xpc_data_create(bytes, length);
	if (xotmp == NULL)
		return;
	xpc_dictionary_set_value(xdict, key, xotmp);
	xpc_release(xotmp);
}

void
xpc_dictionary_set_uuid(xpc_object_t xdict, const char *key, const uuid_t uuid)
{
	struct xpc_object *xo, *xotmp;

	xo = xdict;
	xotmp = xpc_uuid_create(uuid);
	if (xotmp == NULL)
		return;
	xpc_dictionary_set_value(xdict, key, xotmp);
	xpc_release(xotmp);
}

void
xpc_dictionary_set_fd(xpc_object_t xdict, const char *key, int fd)
{
	xpc_object_t value;

	value = xpc_fd_create(fd);
	if (value == NULL)
		return;
	xpc_dictionary_set_value(xdict, key, value);
	xpc_release(value);
}

int
xpc_dictionary_dup_fd(xpc_object_t xdict, const char *key)
{

	return (xpc_fd_dup(xpc_dictionary_get_value(xdict, key)));
}

void
xpc_dictionary_set_string(xpc_object_t xdict, const char *key, const char *value)
{
	struct xpc_object *xo, *xotmp;

	xo = xdict;
	xotmp = xpc_string_create(value);
	if (xotmp == NULL)
		return;
	xpc_dictionary_set_value(xdict, key, xotmp);
	xpc_release(xotmp);
}

bool
xpc_dictionary_get_bool(xpc_object_t xdict, const char *key)
{
	xpc_object_t xo;

	xo = xpc_dictionary_get_value(xdict, key);
	return (xpc_bool_get_value(xo));
}

int64_t
xpc_dictionary_get_int64(xpc_object_t xdict, const char *key)
{
	xpc_object_t xo;

	xo = xpc_dictionary_get_value(xdict, key);
	return (xpc_int64_get_value(xo));
}

uint64_t
xpc_dictionary_get_uint64(xpc_object_t xdict, const char *key)
{
	xpc_object_t xo;

	xo = xpc_dictionary_get_value(xdict, key);
	return (xpc_uint64_get_value(xo));
}

double
xpc_dictionary_get_double(xpc_object_t xdict, const char *key)
{
	struct xpc_object *xo;

	xo = xpc_dictionary_get_value(xdict, key);
	if (xo == NULL || xo->xo_xpc_type != _XPC_TYPE_DOUBLE)
		return (NAN);
	return (xpc_double_get_value(xo));
}

int64_t
xpc_dictionary_get_date(xpc_object_t xdict, const char *key)
{
	struct xpc_object *xo;

	xo = xpc_dictionary_get_value(xdict, key);
	return (xpc_date_get_value(xo));
}

static const uint8_t xpc_empty_data;

const void *
xpc_dictionary_get_data(xpc_object_t xdict, const char *key, size_t *length)
{
	struct xpc_object *xo;

	xo = xpc_dictionary_get_value(xdict, key);
	if (xo == NULL || xo->xo_xpc_type != _XPC_TYPE_DATA) {
		if (length != NULL)
			*length = 0;
		return (NULL);
	}

	if (length != NULL)
		*length = xpc_data_get_length(xo);
	/* An empty value is not a missing one: its address has no bytes. */
	if (xpc_data_get_length(xo) == 0)
		return (&xpc_empty_data);
	return (xpc_data_get_bytes_ptr(xo));
}

const uint8_t *
xpc_dictionary_get_uuid(xpc_object_t xdict, const char *key)
{
	struct xpc_object *xo;

	xo = xpc_dictionary_get_value(xdict, key);
	return (xpc_uuid_get_bytes(xo));
}

const char *
xpc_dictionary_get_string(xpc_object_t xdict, const char *key)
{
	xpc_object_t xo;

	xo = xpc_dictionary_get_value(xdict, key);
	return (xpc_string_get_string_ptr(xo));
}

bool
xpc_dictionary_apply(xpc_object_t xdict, xpc_dictionary_applier_t applier)
{
	struct xpc_object *xo, *xotmp;
	struct xpc_dict_head *head;
	struct xpc_dict_pair *pair;

	xo = xdict;
	head = &xo->xo_dict;

	TAILQ_FOREACH(pair, head, xo_link) {
		if (!applier(pair->key, pair->value))
			return (false);
	}

	return (true);
}
