/*-
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 2021 Vladimir Kondratyev <wulf@FreeBSD.org>
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are
 * met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in
 *    the documentation and/or other materials provided with the
 *    distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY THE AUTHOR AND CONTRIBUTORS ``AS IS'' AND
 * ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE LIABLE
 * FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
 * OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
 * HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
 * LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
 * OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
 * SUCH DAMAGE.
 */

#ifndef _LINUXKPI_LINUX_ANON_INODES_H_
#define _LINUXKPI_LINUX_ANON_INODES_H_

#include <sys/fcntl.h>

#include <linux/err.h>
#include <linux/fs.h>
#include <linux/file.h>
#include <linux/types.h>

static inline struct file *
anon_inode_getfile(const char *name __unused,
    const struct file_operations *fops, void *priv, int flags __unused)
{
	struct file *file;

	/* As Linux: the file holds the module of its operations. */
	if (!linux_file_module_get(fops->owner))
		return (ERR_PTR(-ENOENT));
	file = alloc_file(FMODE_READ, fops);
	file->f_modref = fops->owner;
	file->private_data = priv;

	return (file);
}

/*
 * Create an anonymous file as anon_inode_getfile() does and install it in a
 * new file descriptor of the current process.  O_CLOEXEC in flags sets
 * close-on-exec on the descriptor.  Returns the descriptor, or a negative
 * error number; on error, nothing is left installed.
 */
static inline int
anon_inode_getfd(const char *name, const struct file_operations *fops,
    void *priv, int flags)
{
	struct file *file;
	int fd;

	fd = get_unused_fd_flags(flags & O_CLOEXEC);
	if (fd < 0)
		return (fd);
	file = anon_inode_getfile(name, fops, priv, flags);
	if (IS_ERR(file)) {
		put_unused_fd(fd);
		return (PTR_ERR(file));
	}
	fd_install(fd, file);
	return (fd);
}

#endif	/* _LINUXKPI_LINUX_ANON_INODES_H_ */
