/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Linux-style sysctl tables (<linux/sysctl.h>) published in the sysctl(9)
 * tree.  The path components become sysctl nodes, shared with any existing
 * node of the same name; each table entry becomes a string sysctl whose
 * handler converts the request into a call of the entry's Linux handler, so
 * that "sysctl dev.xe.observation_paranoid=0" behaves like writing "0" to
 * /proc/sys/dev/xe/observation_paranoid on Linux.
 */

#include <sys/param.h>
#include <sys/systm.h>
#include <sys/kernel.h>
#include <sys/limits.h>
#include <sys/malloc.h>
#include <sys/sysctl.h>

#include <linux/kernel.h>
#include <linux/sysctl.h>

static MALLOC_DEFINE(M_LKPI_SYSCTL, "lkpisysctl", "LinuxKPI sysctl tables");

/* Largest text exchanged with a handler, terminating NUL included. */
#define	LKPI_SYSCTL_TEXT	PAGE_SIZE

const int lkpi_sysctl_vals[] = {
	0, 1, 2, 3, 4, 100, 200, 1000, 3000, INT_MAX, 65535, -1
};

struct ctl_table_header {
	struct sysctl_ctx_list	ctx;
};

/*
 * Read and write the integers of table->data as text: on read, the values
 * separated by tabs and followed by a newline; on write, values separated by
 * white space.  min and max, when not NULL, bound every written value; a
 * value out of bounds, a malformed number or too many values fail the whole
 * write with -EINVAL and leave the data unchanged.
 */
static int
lkpi_proc_intvec(const struct ctl_table *table, int write, void *buffer,
    size_t *lenp, loff_t *ppos, const int *min, const int *max)
{
	int *data = table->data;
	size_t count, done, i, len;
	char *text, *p, *end;
	int *vals;
	long v;
	int error, n;

	count = table->maxlen > 0 ? (size_t)table->maxlen / sizeof(int) : 0;
	if (data == NULL || count == 0 || *lenp == 0 ||
	    (write == 0 && *ppos != 0)) {
		*lenp = 0;
		return (0);
	}

	if (write == 0) {
		p = buffer;
		len = *lenp;
		done = 0;
		for (i = 0; i < count; i++) {
			n = snprintf(p + done, len - done, "%s%d",
			    i == 0 ? "" : "\t", data[i]);
			if (n < 0 || (size_t)n >= len - done)
				break;
			done += n;
		}
		if (done < len)
			p[done++] = '\n';
		*lenp = done;
		*ppos += done;
		return (0);
	}

	/* Write: a NUL-terminated copy of the text, then all values. */
	text = malloc(*lenp + 1, M_LKPI_SYSCTL, M_WAITOK);
	memcpy(text, buffer, *lenp);
	text[*lenp] = '\0';
	vals = malloc(count * sizeof(*vals), M_LKPI_SYSCTL, M_WAITOK);
	error = 0;
	n = 0;
	p = text;
	for (;;) {
		while (*p == ' ' || *p == '\t' || *p == '\n')
			p++;
		if (*p == '\0')
			break;
		if (n == (int)count) {
			error = -EINVAL;
			break;
		}
		v = strtol(p, &end, 10);
		if (end == p || (*end != '\0' && *end != ' ' && *end != '\t' &&
		    *end != '\n') || v < INT_MIN || v > INT_MAX ||
		    (min != NULL && v < *min) || (max != NULL && v > *max)) {
			error = -EINVAL;
			break;
		}
		vals[n++] = (int)v;
		p = end;
	}
	if (error == 0) {
		for (i = 0; i < (size_t)n; i++)
			data[i] = vals[i];
		*ppos += *lenp;
	}
	free(vals, M_LKPI_SYSCTL);
	free(text, M_LKPI_SYSCTL);
	return (error);
}

int
lkpi_proc_dointvec(const struct ctl_table *table, int write, void *buffer,
    size_t *lenp, loff_t *ppos)
{
	return (lkpi_proc_intvec(table, write, buffer, lenp, ppos, NULL, NULL));
}

int
lkpi_proc_dointvec_minmax(const struct ctl_table *table, int write,
    void *buffer, size_t *lenp, loff_t *ppos)
{
	return (lkpi_proc_intvec(table, write, buffer, lenp, ppos,
	    table->extra1, table->extra2));
}

/*
 * sysctl(9) handler of a table entry: the current text, as the Linux
 * handler produces it for a read (without its final newline), then, for a
 * write, the new text passed to the Linux handler.
 */
static int
lkpi_sysctl_handler(SYSCTL_HANDLER_ARGS)
{
	const struct ctl_table *table = arg1;
	char *text;
	size_t len;
	loff_t pos;
	int error;

	text = malloc(LKPI_SYSCTL_TEXT, M_LKPI_SYSCTL, M_WAITOK | M_ZERO);
	len = LKPI_SYSCTL_TEXT - 1;
	pos = 0;
	error = -table->proc_handler(table, 0, text, &len, &pos);
	if (error == 0) {
		if (len > 0 && text[len - 1] == '\n')
			len--;
		text[len] = '\0';
		error = SYSCTL_OUT(req, text, len + 1);
	}
	if (error != 0 || req->newptr == NULL)
		goto out;

	len = req->newlen - req->newidx;
	if (len >= LKPI_SYSCTL_TEXT) {
		error = EINVAL;
		goto out;
	}
	memset(text, 0, LKPI_SYSCTL_TEXT);
	error = SYSCTL_IN(req, text, len);
	if (error != 0)
		goto out;
	/* sysctl(8) may send the terminating NUL of the string. */
	len = strnlen(text, len);
	pos = 0;
	error = -table->proc_handler(table, 1, text, &len, &pos);
out:
	free(text, M_LKPI_SYSCTL);
	return (error);
}

struct ctl_table_header *
lkpi_register_sysctl_sz(const char *path, const struct ctl_table *table,
    size_t table_size)
{
	struct ctl_table_header *header;
	struct sysctl_oid_list *parent;
	struct sysctl_oid *oid;
	char *copy, *rest, *name;
	size_t i;

	header = malloc(sizeof(*header), M_LKPI_SYSCTL, M_WAITOK | M_ZERO);
	sysctl_ctx_init(&header->ctx);
	copy = strdup(path, M_LKPI_SYSCTL);

	parent = &sysctl__children;
	rest = copy;
	while ((name = strsep(&rest, "/")) != NULL) {
		if (*name == '\0')
			continue;
		/*
		 * A static node ("dev") must stay out of the context:
		 * sysctl_ctx_free() cannot remove it and would then remove
		 * nothing at all.  Static nodes are never removed: use it.
		 */
		sysctl_wlock();
		SYSCTL_FOREACH(oid, parent) {
			if (strcmp(oid->oid_name, name) == 0)
				break;
		}
		if (oid != NULL && ((oid->oid_kind & CTLFLAG_DYN) != 0 ||
		    (oid->oid_kind & CTLTYPE) != CTLTYPE_NODE))
			oid = NULL;
		sysctl_wunlock();
		if (oid != NULL) {
			parent = SYSCTL_CHILDREN(oid);
			continue;
		}
		oid = SYSCTL_ADD_NODE(&header->ctx, parent, OID_AUTO, name,
		    CTLFLAG_RW | CTLFLAG_MPSAFE, NULL, "");
		if (oid == NULL)
			goto fail;
		parent = SYSCTL_CHILDREN(oid);
	}

	for (i = 0; i < table_size; i++) {
		if (table[i].procname == NULL)
			break;
		if (table[i].proc_handler == NULL)
			goto fail;
		/* SYSCTL_ADD_PROC() checks constant flags at compile time. */
		if ((table[i].mode & 0222) != 0)
			oid = SYSCTL_ADD_PROC(&header->ctx, parent, OID_AUTO,
			    table[i].procname,
			    CTLTYPE_STRING | CTLFLAG_RW | CTLFLAG_MPSAFE,
			    __DECONST(void *, &table[i]), 0,
			    lkpi_sysctl_handler, "A", "");
		else
			oid = SYSCTL_ADD_PROC(&header->ctx, parent, OID_AUTO,
			    table[i].procname,
			    CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_MPSAFE,
			    __DECONST(void *, &table[i]), 0,
			    lkpi_sysctl_handler, "A", "");
		if (oid == NULL)
			goto fail;
	}

	free(copy, M_LKPI_SYSCTL);
	return (header);

fail:
	free(copy, M_LKPI_SYSCTL);
	sysctl_ctx_free(&header->ctx);
	free(header, M_LKPI_SYSCTL);
	return (NULL);
}

void
lkpi_unregister_sysctl_table(struct ctl_table_header *header)
{
	if (header == NULL)
		return;
	sysctl_ctx_free(&header->ctx);
	free(header, M_LKPI_SYSCTL);
}
