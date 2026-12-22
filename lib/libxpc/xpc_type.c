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

#include <sys/param.h>
#include <mach/mach.h>
#include <xpc/launchd.h>
#include <time.h>
#include "xpc_internal.h"

struct _xpc_type_s {
	uint8_t xt_type;
};

struct _xpc_dictionary_s {
	uint8_t			xo_xpc_type;
	uint16_t		xo_flags;
	volatile uint32_t	xo_refcnt;
	size_t			xo_size;
	xpc_u			xo_u;
	audit_token_t *		xo_audit_token;
	TAILQ_ENTRY(xpc_object) xo_link;
};

typedef const struct _xpc_type_s xt;
xt _xpc_type_array = { .xt_type = _XPC_TYPE_ARRAY };
xt _xpc_type_bool = { .xt_type = _XPC_TYPE_BOOL };
xt _xpc_type_connection = { .xt_type = _XPC_TYPE_CONNECTION };
xt _xpc_type_data = { .xt_type = _XPC_TYPE_DATA };
xt _xpc_type_date = { .xt_type = _XPC_TYPE_DATE };
xt _xpc_type_dictionary = { .xt_type = _XPC_TYPE_DICTIONARY };
xt _xpc_type_endpoint = { .xt_type = _XPC_TYPE_ENDPOINT };
xt _xpc_type_null = { .xt_type = _XPC_TYPE_NULL };
xt _xpc_type_error = { .xt_type = _XPC_TYPE_ERROR };
xt _xpc_type_fd = { .xt_type = _XPC_TYPE_FD };
xt _xpc_type_int64 = { .xt_type = _XPC_TYPE_INT64 };
xt _xpc_type_uint64 = { .xt_type = _XPC_TYPE_UINT64 };
xt _xpc_type_shmem = { .xt_type = _XPC_TYPE_SHMEM };
xt _xpc_type_string = { .xt_type = _XPC_TYPE_STRING };
xt _xpc_type_uuid = { .xt_type = _XPC_TYPE_UUID };
xt _xpc_type_double = { .xt_type = _XPC_TYPE_DOUBLE };

const char *const _xpc_error_key_description = "XPCErrorDescription";

static const struct xpc_object xpc_error_connection_interrupted_desc = {
	.xo_xpc_type = _XPC_TYPE_STRING,
	.xo_flags = _XPC_GLOBAL_OBJECT_FLAG,
	.xo_refcnt = (uint32_t)-1,
	.xo_size = sizeof("Connection interrupted") - 1,
	.xo_u.str = "Connection interrupted",
	.xo_audit_token = NULL,
};

static const struct xpc_object xpc_error_connection_invalid_desc = {
	.xo_xpc_type = _XPC_TYPE_STRING,
	.xo_flags = _XPC_GLOBAL_OBJECT_FLAG,
	.xo_refcnt = (uint32_t)-1,
	.xo_size = sizeof("Connection invalid") - 1,
	.xo_u.str = "Connection invalid",
	.xo_audit_token = NULL,
};

static struct xpc_dict_pair xpc_error_connection_interrupted_pair = {
	.key = "XPCErrorDescription",
	.value = __DECONST(struct xpc_object *,
	    &xpc_error_connection_interrupted_desc),
	.xo_link.tqe_next = NULL,
	.xo_link.tqe_prev = NULL,
};

static struct xpc_dict_pair xpc_error_connection_invalid_pair = {
	.key = "XPCErrorDescription",
	.value = __DECONST(struct xpc_object *,
	    &xpc_error_connection_invalid_desc),
	.xo_link.tqe_next = NULL,
	.xo_link.tqe_prev = NULL,
};

const struct _xpc_dictionary_s _xpc_error_connection_interrupted = {
	.xo_xpc_type = _XPC_TYPE_ERROR,
	.xo_flags = _XPC_GLOBAL_OBJECT_FLAG,
	.xo_refcnt = (uint32_t)-1,
	.xo_size = 1,
	.xo_u.dict.tqh_first = &xpc_error_connection_interrupted_pair,
	.xo_u.dict.tqh_last =
	    &xpc_error_connection_interrupted_pair.xo_link.tqe_next,
	.xo_audit_token = NULL,
};

const struct _xpc_dictionary_s _xpc_error_connection_invalid = {
	.xo_xpc_type = _XPC_TYPE_ERROR,
	.xo_flags = _XPC_GLOBAL_OBJECT_FLAG,
	.xo_refcnt = (uint32_t)-1,
	.xo_size = 1,
	.xo_u.dict.tqh_first = &xpc_error_connection_invalid_pair,
	.xo_u.dict.tqh_last =
	    &xpc_error_connection_invalid_pair.xo_link.tqe_next,
	.xo_audit_token = NULL,
};

/*
 * Nothing delivers these two yet. They exist so that a program that compares
 * an event with them links, and finds that no event is either.
 */
static const struct xpc_object xpc_error_termination_imminent_desc = {
	.xo_xpc_type = _XPC_TYPE_STRING,
	.xo_flags = _XPC_GLOBAL_OBJECT_FLAG,
	.xo_refcnt = (uint32_t)-1,
	.xo_size = sizeof("Termination imminent") - 1,
	.xo_u.str = "Termination imminent",
	.xo_audit_token = NULL,
};

static struct xpc_dict_pair xpc_error_termination_imminent_pair = {
	.key = "XPCErrorDescription",
	.value = __DECONST(struct xpc_object *,
	    &xpc_error_termination_imminent_desc),
	.xo_link.tqe_next = NULL,
	.xo_link.tqe_prev = NULL,
};

const struct _xpc_dictionary_s _xpc_error_termination_imminent = {
	.xo_xpc_type = _XPC_TYPE_ERROR,
	.xo_flags = _XPC_GLOBAL_OBJECT_FLAG,
	.xo_refcnt = (uint32_t)-1,
	.xo_size = 1,
	.xo_u.dict.tqh_first = &xpc_error_termination_imminent_pair,
	.xo_u.dict.tqh_last =
	    &xpc_error_termination_imminent_pair.xo_link.tqe_next,
	.xo_audit_token = NULL,
};

static const struct xpc_object xpc_error_peer_code_signing_requirement_desc = {
	.xo_xpc_type = _XPC_TYPE_STRING,
	.xo_flags = _XPC_GLOBAL_OBJECT_FLAG,
	.xo_refcnt = (uint32_t)-1,
	.xo_size = sizeof("Peer code signing requirement not met") - 1,
	.xo_u.str = "Peer code signing requirement not met",
	.xo_audit_token = NULL,
};

static struct xpc_dict_pair xpc_error_peer_code_signing_requirement_pair = {
	.key = "XPCErrorDescription",
	.value = __DECONST(struct xpc_object *,
	    &xpc_error_peer_code_signing_requirement_desc),
	.xo_link.tqe_next = NULL,
	.xo_link.tqe_prev = NULL,
};

const struct _xpc_dictionary_s _xpc_error_peer_code_signing_requirement = {
	.xo_xpc_type = _XPC_TYPE_ERROR,
	.xo_flags = _XPC_GLOBAL_OBJECT_FLAG,
	.xo_refcnt = (uint32_t)-1,
	.xo_size = 1,
	.xo_u.dict.tqh_first = &xpc_error_peer_code_signing_requirement_pair,
	.xo_u.dict.tqh_last =
	    &xpc_error_peer_code_signing_requirement_pair.xo_link.tqe_next,
	.xo_audit_token = NULL,
};

/* The two booleans: every boolean object is one of them. */
struct _xpc_bool_s {
	struct xpc_object	xb_object;
};

const struct _xpc_bool_s _xpc_bool_true = {
	.xb_object = {
		.xo_xpc_type = _XPC_TYPE_BOOL,
		.xo_flags = _XPC_GLOBAL_OBJECT_FLAG,
		.xo_refcnt = (uint32_t)-1,
		.xo_size = 1,
		.xo_u.b = true,
	},
};

const struct _xpc_bool_s _xpc_bool_false = {
	.xb_object = {
		.xo_xpc_type = _XPC_TYPE_BOOL,
		.xo_flags = _XPC_GLOBAL_OBJECT_FLAG,
		.xo_refcnt = (uint32_t)-1,
		.xo_size = 1,
		.xo_u.b = false,
	},
};

static size_t xpc_data_hash(const uint8_t *data, size_t length);

static xpc_type_t xpc_typemap[] = {
	NULL,
	XPC_TYPE_DICTIONARY,
	XPC_TYPE_ARRAY,
	XPC_TYPE_BOOL,
	XPC_TYPE_CONNECTION,
	XPC_TYPE_ENDPOINT,
	XPC_TYPE_NULL,
	NULL,
	XPC_TYPE_INT64,
	XPC_TYPE_UINT64,
	XPC_TYPE_DATE,
	XPC_TYPE_DATA,
	XPC_TYPE_STRING,
	XPC_TYPE_UUID,
	XPC_TYPE_FD,
	XPC_TYPE_SHMEM,
	XPC_TYPE_ERROR,
	XPC_TYPE_DOUBLE
};

static const char *xpc_typestr[] = {
	"invalid",
	"dictionary",
	"array",
	"bool",
	"connection",
	"endpoint",
	"null",
	"invalid",
	"int64",
	"uint64",
	"date",
	"data",
	"string",
	"uuid",
	"fd",
	"shmem",
	"error",
	"double"
};

__private_extern__ struct xpc_object *
_xpc_prim_create(int type, xpc_u value, size_t size)
{

	return (_xpc_prim_create_flags(type, value, size, 0));
}

__private_extern__ struct xpc_object *
_xpc_prim_create_flags(int type, xpc_u value, size_t size, uint16_t flags)
{
	struct xpc_object *xo;

	if ((xo = malloc(sizeof(*xo))) == NULL)
		return (NULL);

	xo->xo_size = size;
	xo->xo_xpc_type = type;
	xo->xo_flags = flags;
	xo->xo_u = value;
	xo->xo_refcnt = 1;
	xo->xo_audit_token = NULL;
	xo->xo_reply_port = MACH_PORT_NULL;
	xo->xo_reply_once = MACH_PORT_NULL;
	/* A NULL tqe_prev marks an object that is in no array. */
	xo->xo_link.tqe_next = NULL;
	xo->xo_link.tqe_prev = NULL;

	if (type == _XPC_TYPE_DICTIONARY)
		TAILQ_INIT(&xo->xo_dict);

	if (type == _XPC_TYPE_ARRAY)
		TAILQ_INIT(&xo->xo_array);

	return (xo);
}

xpc_object_t
xpc_null_create(void)
{
	xpc_u val;
	return _xpc_prim_create(_XPC_TYPE_NULL, val, 0);
}

xpc_object_t
xpc_bool_create(bool value)
{

	return (__DECONST(xpc_object_t, value ? XPC_BOOL_TRUE :
	    XPC_BOOL_FALSE));
}

bool
xpc_bool_get_value(xpc_object_t xbool)
{
	struct xpc_object *xo;

	xo = xbool;
	if (xo == NULL)
		return (0);

	if (xo->xo_xpc_type == _XPC_TYPE_BOOL)
		return (xo->xo_bool);

	return (false);
}

xpc_object_t
xpc_int64_create(int64_t value)
{
	xpc_u val;

	val.i = value;
	return _xpc_prim_create(_XPC_TYPE_INT64, val, 1);
}

int64_t
xpc_int64_get_value(xpc_object_t xint)
{
	struct xpc_object *xo;

	xo = xint;
	if (xo == NULL)
		return (0);

	if (xo->xo_xpc_type == _XPC_TYPE_INT64)
		return (xo->xo_int);

	return (0);	
}

xpc_object_t
xpc_uint64_create(uint64_t value)
{
	xpc_u val;

	val.ui = value;
	return _xpc_prim_create(_XPC_TYPE_UINT64, val, 1);
}

uint64_t
xpc_uint64_get_value(xpc_object_t xuint)
{
	struct xpc_object *xo;

	xo = xuint;
	if (xo == NULL)
		return (0);

	if (xo->xo_xpc_type == _XPC_TYPE_UINT64)
		return (xo->xo_uint);

	return (0);
}

xpc_object_t
xpc_double_create(double value)
{
	xpc_u val;

	val.d = value;
	return _xpc_prim_create(_XPC_TYPE_DOUBLE, val, 1);
}

double
xpc_double_get_value(xpc_object_t xdouble)
{
	struct xpc_object *xo = xdouble;

	if (xo->xo_xpc_type == _XPC_TYPE_DOUBLE)
		return (xo->xo_d);

	return (0);	
}

xpc_object_t
xpc_date_create(int64_t interval)
{
	xpc_u val;

	val.i = interval;
	return _xpc_prim_create(_XPC_TYPE_DATE, val, 1);
}

xpc_object_t
xpc_date_create_from_current(void)
{
	struct timespec now;

	(void)clock_gettime(CLOCK_REALTIME, &now);
	return (xpc_date_create((int64_t)now.tv_sec * 1000000000 +
	    now.tv_nsec));
}

int64_t
xpc_date_get_value(xpc_object_t xdate)
{
	struct xpc_object *xo = xdate;

	if (xo == NULL)
		return (0);

	if (xo->xo_xpc_type == _XPC_TYPE_DATE)
		return (xo->xo_int);

	return (0);	
}

xpc_object_t
xpc_data_create(const void *bytes, size_t length)
{
	struct xpc_object *xo;
	void *copy;
	xpc_u val;

	copy = NULL;
	if (length > 0) {
		if ((copy = malloc(length)) == NULL)
			return (NULL);
		memcpy(copy, bytes, length);
	}
	val.ptr = (uintptr_t)copy;
	if ((xo = _xpc_prim_create(_XPC_TYPE_DATA, val, length)) == NULL)
		free(copy);
	return (xo);
}

xpc_object_t
xpc_data_create_with_dispatch_data(dispatch_data_t ddata)
{
	dispatch_data_t map;
	xpc_object_t xo;
	const void *bytes;
	size_t length;

	/* The regions as one buffer, which the object then copies. */
	bytes = NULL;
	length = 0;
	if ((map = dispatch_data_create_map(ddata, &bytes, &length)) == NULL)
		return (NULL);
	xo = xpc_data_create(bytes, length);
	dispatch_release(map);
	return (xo);
}

size_t
xpc_data_get_length(xpc_object_t xdata)
{
	struct xpc_object *xo = xdata;

	if (xo == NULL)
		return (0);

	if (xo->xo_xpc_type == _XPC_TYPE_DATA)
		return (xo->xo_size);

	return (0);	
}

const void *
xpc_data_get_bytes_ptr(xpc_object_t xdata)
{
	struct xpc_object *xo = xdata;

	if (xo == NULL)
		return (NULL);

	if (xo->xo_xpc_type == _XPC_TYPE_DATA)
		return ((const void *)xo->xo_ptr);

	return (0);	
}

size_t
xpc_data_get_bytes(xpc_object_t xdata, void *buffer, size_t off, size_t length)
{
	const uint8_t *bytes;
	size_t size;

	/* Neither an object that is not data nor empty data has a length. */
	size = xpc_data_get_length(xdata);
	if (off >= size)
		return (0);
	bytes = xpc_data_get_bytes_ptr(xdata);
	length = MIN(length, size - off);
	memcpy(buffer, bytes + off, length);
	return (length);
}

/* The object takes ownership of str, which destroy frees. */
static struct xpc_object *
xpc_string_own(char *str)
{
	struct xpc_object *xo;
	xpc_u val;

	if (str == NULL)
		return (NULL);
	val.str = str;
	if ((xo = _xpc_prim_create(_XPC_TYPE_STRING, val, strlen(str))) == NULL)
		free(str);
	return (xo);
}

xpc_object_t
xpc_string_create(const char *string)
{

	return (xpc_string_own(strdup(string)));
}

xpc_object_t
xpc_string_create_with_format(const char *fmt, ...)
{
	va_list ap;
	char *str;

	va_start(ap, fmt);
	if (vasprintf(&str, fmt, ap) < 0)
		str = NULL;
	va_end(ap);
	return (xpc_string_own(str));
}

xpc_object_t
xpc_string_create_with_format_and_arguments(const char *fmt, va_list ap)
{
	char *str;

	if (vasprintf(&str, fmt, ap) < 0)
		str = NULL;
	return (xpc_string_own(str));
}

size_t
xpc_string_get_length(xpc_object_t xstring)
{
	struct xpc_object *xo = xstring;

	if (xo == NULL)
		return (0);

	if (xo->xo_xpc_type == _XPC_TYPE_STRING)
		return (xo->xo_size);

	return (0);
}

const char *
xpc_string_get_string_ptr(xpc_object_t xstring)
{
	struct xpc_object *xo = xstring;

	if (xo == NULL)
		return (NULL);

	if (xo->xo_xpc_type == _XPC_TYPE_STRING)
		return (xo->xo_str);

	return (NULL);
}

xpc_object_t
xpc_uuid_create(const uuid_t uuid)
{
	xpc_u val;

	memcpy(val.uuid, uuid, sizeof(uuid_t));
	return _xpc_prim_create(_XPC_TYPE_UUID, val, 1);
}

const uint8_t *
xpc_uuid_get_bytes(xpc_object_t xuuid)
{
	struct xpc_object *xo;

	xo = xuuid;
	if (xo == NULL)
		return (NULL);

	if (xo->xo_xpc_type == _XPC_TYPE_UUID)
		return ((uint8_t*)&xo->xo_uuid);

	return (NULL);
}

/* The object holds its own duplicate, which destroy closes. */
xpc_object_t
xpc_fd_create(int fd)
{
	struct xpc_object *xo;
	xpc_u val;

	memset(&val, 0, sizeof(val));
	/* Descriptor zero is MACH_PORT_NULL in a Mach message. */
	if (fd < 0 || (val.fd = fcntl(fd, F_DUPFD_CLOEXEC, 1)) < 0)
		return (NULL);
	if ((xo = _xpc_prim_create(_XPC_TYPE_FD, val, 1)) == NULL)
		(void)close(val.fd);
	return (xo);
}

int
xpc_fd_dup(xpc_object_t xfd)
{
	struct xpc_object *xo;

	xo = xfd;
	if (xo == NULL || xo->xo_xpc_type != _XPC_TYPE_FD)
		return (-1);
	return (dup(xo->xo_fd));
}

xpc_type_t
xpc_get_type(xpc_object_t obj)
{
	struct xpc_object *xo;

	xo = obj;
	return (xpc_typemap[xo->xo_xpc_type]);
}

bool
xpc_equal(xpc_object_t x1, xpc_object_t x2)
{

	return (x1 == x2);
}

static size_t
xpc_data_hash(const uint8_t *data, size_t length)
{
    size_t hash = 5381;

    while (length--)
        hash = ((hash << 5) + hash) + data[length];

    return (hash);
}

size_t
xpc_hash(xpc_object_t obj)
{
	struct xpc_object *xo;
	__block size_t hash = 0;

	xo = obj;
	switch (xo->xo_xpc_type) {
	case _XPC_TYPE_BOOL:
	case _XPC_TYPE_INT64:
	case _XPC_TYPE_UINT64:
	case _XPC_TYPE_DATE:
	case _XPC_TYPE_ENDPOINT:
		return ((size_t)xo->xo_u.ui);

	case _XPC_TYPE_STRING:
		return (xpc_data_hash(
		    xpc_string_get_string_ptr(obj),
		    xpc_string_get_length(obj)));

	case _XPC_TYPE_DATA:
		return (xpc_data_hash(
		    xpc_data_get_bytes_ptr(obj),
		    xpc_data_get_length(obj)));

	case _XPC_TYPE_DICTIONARY:
		xpc_dictionary_apply(obj, ^(const char *k, xpc_object_t v) {
			hash ^= xpc_data_hash(k, strlen(k));
			hash ^= xpc_hash(v);
			return ((bool)true);
		});
		return (hash);

	case _XPC_TYPE_ARRAY:
		xpc_array_apply(obj, ^(size_t idx, xpc_object_t v) {
			hash ^= xpc_hash(v);
			return ((bool)true);
		});
		return (hash);
	}
}

__private_extern__ const char *
_xpc_get_type_name(xpc_object_t obj)
{
	struct xpc_object *xo;

	xo = obj;
	return (xpc_typestr[xo->xo_xpc_type]);	
}
