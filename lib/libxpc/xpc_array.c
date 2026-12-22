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
#include <xpc/launchd.h>
#include "xpc_internal.h"

/*
 * Arrays link through the element's xo_link, so an object can be in one
 * array at a time. A second insert is refused, leaving both lists intact.
 */
static bool
xpc_array_admit(struct xpc_object *value)
{

	if ((value->xo_flags & _XPC_GLOBAL_OBJECT_FLAG) == 0 &&
	    value->xo_link.tqe_prev == NULL)
		return (true);
	fprintf(stderr, "xpc_array: object %p is already in an array; "
	    "insert refused\n", value);
	return (false);
}

/*
 * What an array links for value, with the array's reference; NULL when value
 * is refused. The two booleans are shared and carry no link, so the array
 * links an object of its own in a boolean's place, and
 * xpc_array_element_value() gives the constant back.
 */
static struct xpc_object *
xpc_array_element(struct xpc_object *value)
{
	xpc_u val;

	if (value->xo_xpc_type == _XPC_TYPE_BOOL) {
		memset(&val, 0, sizeof(val));
		val.b = value->xo_bool;
		return (_xpc_prim_create(_XPC_TYPE_BOOL, val, 1));
	}
	if (!xpc_array_admit(value))
		return (NULL);
	return (xpc_retain(value));
}

static xpc_object_t
xpc_array_element_value(struct xpc_object *element)
{

	if (element->xo_xpc_type == _XPC_TYPE_BOOL)
		return (xpc_bool_create(element->xo_bool));
	return (element);
}

xpc_object_t
xpc_array_create_empty(void)
{

	return (xpc_array_create(NULL, 0));
}

xpc_object_t
xpc_array_create(const xpc_object_t *objects, size_t count)
{
	struct xpc_object *xo;
	size_t i;
	xpc_u val;

	xo = _xpc_prim_create(_XPC_TYPE_ARRAY, val, 0);
	
	for (i = 0; i < count; i++)
		xpc_array_append_value(xo, objects[i]);

	return (xo);
}

void
xpc_array_set_value(xpc_object_t xarray, size_t index, xpc_object_t value)
{
	struct xpc_object *xo, *xotmp, *xotmp2, *element;
	struct xpc_array_head *arr;
	size_t i;

	xo = xarray;
	arr = &xo->xo_array;
	i = 0;

	if (index == XPC_ARRAY_APPEND)
		return xpc_array_append_value(xarray, value);

	if (index >= (size_t)xo->xo_size)
		return;

	TAILQ_FOREACH_SAFE(xotmp, arr, xo_link, xotmp2) {
		if (i++ == index) {
			if (xotmp == (struct xpc_object *)value)
				return;
			if ((element = xpc_array_element(value)) == NULL)
				return;
			TAILQ_INSERT_AFTER(arr, xotmp, element, xo_link);
			TAILQ_REMOVE(arr, xotmp, xo_link);
			xotmp->xo_link.tqe_next = NULL;
			xotmp->xo_link.tqe_prev = NULL;
			xpc_release(xotmp);
			break;
		}
	}
}
	
void
xpc_array_append_value(xpc_object_t xarray, xpc_object_t value)
{
	struct xpc_object *xo, *element;
	struct xpc_array_head *arr;
	
	xo = xarray;
	arr = &xo->xo_array;

	if ((element = xpc_array_element(value)) == NULL)
		return;
	TAILQ_INSERT_TAIL(arr, element, xo_link);
	xo->xo_size++;
}


xpc_object_t
xpc_array_get_value(xpc_object_t xarray, size_t index)
{
	struct xpc_object *xo, *xotmp;
	struct xpc_array_head *arr;
	size_t i;

	xo = xarray;
	arr = &xo->xo_array;
	i = 0;

	if (index >= xo->xo_size)
		return (NULL);
	
	TAILQ_FOREACH(xotmp, arr, xo_link) {
		if (i++ == index)
			return (xpc_array_element_value(xotmp));
	}

	return (NULL);
}

size_t
xpc_array_get_count(xpc_object_t xarray)
{
	struct xpc_object *xo;

	xo = xarray;
	return (xo->xo_size);
}

void
xpc_array_set_bool(xpc_object_t xarray, size_t index, bool value)
{
	struct xpc_object *xo, *xotmp;

	xo = xarray;
	xotmp = xpc_bool_create(value);
	if (xotmp == NULL)
		return;
	xpc_array_set_value(xarray, index, xotmp);
	xpc_release(xotmp);
}


void
xpc_array_set_int64(xpc_object_t xarray, size_t index, int64_t value)
{
	struct xpc_object *xo, *xotmp;

	xo = xarray;
	xotmp = xpc_int64_create(value);
	if (xotmp == NULL)
		return;
	xpc_array_set_value(xarray, index, xotmp);
	xpc_release(xotmp);
}

void
xpc_array_set_uint64(xpc_object_t xarray, size_t index, uint64_t value)
{
	struct xpc_object *xo, *xotmp;

	xo = xarray;
	xotmp = xpc_uint64_create(value);
	if (xotmp == NULL)
		return;
	xpc_array_set_value(xarray, index, xotmp);
	xpc_release(xotmp);
}

void
xpc_array_set_double(xpc_object_t xarray, size_t index, double value)
{
	struct xpc_object *xo, *xotmp;

	xo = xarray;
	xotmp = xpc_double_create(value);
	if (xotmp == NULL)
		return;
	xpc_array_set_value(xarray, index, xotmp);
	xpc_release(xotmp);
}

void
xpc_array_set_date(xpc_object_t xarray, size_t index, int64_t value)
{
	struct xpc_object *xo, *xotmp;

	xo = xarray;
	xotmp = xpc_date_create(value);
	if (xotmp == NULL)
		return;
	xpc_array_set_value(xarray, index, xotmp);
	xpc_release(xotmp);
}

void
xpc_array_set_data(xpc_object_t xarray, size_t index, const void *data,
    size_t length)
{
	struct xpc_object *xo, *xotmp;

	xo = xarray;
	xotmp = xpc_data_create(data, length);
	if (xotmp == NULL)
		return;
	xpc_array_set_value(xarray, index, xotmp);
	xpc_release(xotmp);
}

void
xpc_array_set_string(xpc_object_t xarray, size_t index, const char *string)
{
	struct xpc_object *xo, *xotmp;

	xo = xarray;
	xotmp = xpc_string_create(string);
	if (xotmp == NULL)
		return;
	xpc_array_set_value(xarray, index, xotmp);
	xpc_release(xotmp);
}

void
xpc_array_set_uuid(xpc_object_t xarray, size_t index, const uuid_t value)
{
	struct xpc_object *xo, *xotmp;

	xo = xarray;
	xotmp = xpc_uuid_create(value);
	if (xotmp == NULL)
		return;
	xpc_array_set_value(xarray, index, xotmp);
	xpc_release(xotmp);
}

void
xpc_array_set_fd(xpc_object_t xarray, size_t index, int value)
{
	xpc_object_t xotmp;

	xotmp = xpc_fd_create(value);
	if (xotmp == NULL)
		return;
	xpc_array_set_value(xarray, index, xotmp);
	xpc_release(xotmp);
}

void
xpc_array_set_connection(xpc_object_t xarray, size_t index,
    xpc_connection_t value)
{

}

bool
xpc_array_get_bool(xpc_object_t xarray, size_t index)
{
	struct xpc_object *xotmp;

	xotmp = xpc_array_get_value(xarray, index);
	return (xpc_bool_get_value(xotmp));
}

int64_t
xpc_array_get_int64(xpc_object_t xarray, size_t index)
{
	struct xpc_object *xotmp;

	xotmp = xpc_array_get_value(xarray, index);
	return (xpc_int64_get_value(xotmp));
}

uint64_t
xpc_array_get_uint64(xpc_object_t xarray, size_t index)
{
	struct xpc_object *xotmp;

	xotmp = xpc_array_get_value(xarray, index);
	return (xpc_uint64_get_value(xotmp));
}

double
xpc_array_get_double(xpc_object_t xarray, size_t index)
{
	struct xpc_object *xotmp;

	xotmp = xpc_array_get_value(xarray, index);
	return (xpc_double_get_value(xotmp));
}

int64_t
xpc_array_get_date(xpc_object_t xarray, size_t index)
{
	struct xpc_object *xotmp;

	xotmp = xpc_array_get_value(xarray, index);
	return (xpc_date_get_value(xotmp));
}

const void *
xpc_array_get_data(xpc_object_t xarray, size_t index, size_t *length)
{
	struct xpc_object *xotmp;

	xotmp = xpc_array_get_value(xarray, index);
	if (length != NULL)
		*length = xpc_data_get_length(xotmp);
	return (xpc_data_get_bytes_ptr(xotmp));
}

const uint8_t *
xpc_array_get_uuid(xpc_object_t xarray, size_t index)
{
	struct xpc_object *xotmp;

	xotmp = xpc_array_get_value(xarray, index);
	return (xpc_uuid_get_bytes(xotmp));
}

const char *
xpc_array_get_string(xpc_object_t xarray, size_t index)
{
	struct xpc_object *xotmp;

	xotmp = xpc_array_get_value(xarray, index);
	return (xpc_string_get_string_ptr(xotmp));
}

int
xpc_array_dup_fd(xpc_object_t array, size_t index)
{

	return (xpc_fd_dup(xpc_array_get_value(array, index)));
}

xpc_connection_t
xpc_array_get_connection(xpc_object_t array, size_t index)
{
	/* XXX */
	return (NULL);
}

bool
xpc_array_apply(xpc_object_t xarray, xpc_array_applier_t applier)
{
	struct xpc_object *xo, *xotmp;
	struct xpc_array_head *arr;
	size_t i;

	i = 0;
	xo = xarray;
	arr = &xo->xo_array;

	TAILQ_FOREACH(xotmp, arr, xo_link) {
		if (!applier(i++, xpc_array_element_value(xotmp)))
			return (false);
	}

	return (true);
}
