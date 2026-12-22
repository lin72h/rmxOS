.include <bsd.init.mk>

# tests/lib/libxpc/fixture includes this file to build the same sources under
# another SHLIB_NAME; only the library itself has headers and an archive.
XPC_SRCDIR= ${SRCTOP}/lib/libxpc
.if !defined(SHLIB_NAME)
LIB= xpc
.endif
NO_WERROR= yes

.PATH: ${XPC_SRCDIR} ${XPC_SRCDIR}/xpc

BASE_INCLUDE= -I${SRCTOP}/include/apple
BASE_INCLUDE+= -I${SRCTOP}/lib/libnv
BASE_INCLUDE+= -I${XPC_SRCDIR} -I${SRCTOP}/lib/libdispatch -I${SRCTOP}/lib/liblaunch
BASE_INCLUDE+= -I${SRCTOP}/sbin/launchd -I.
BASE_INCLUDE+= -I${SRCTOP}/include -I${SRCTOP}/sys
CFLAGS+= ${BASE_INCLUDE} -fblocks -g -O0
CFLAGS+= -include ${SRCTOP}/sbin/launchd/rmx_build_compat.h
CFLAGS+= -Wno-error=missing-prototypes
CFLAGS+= -Wno-error=cast-qual
CFLAGS+= -Wno-error=incompatible-pointer-types-discards-qualifiers
CFLAGS+= -Wno-error=unused-variable
CFLAGS+= -Wno-error=uninitialized
CFLAGS+= -Wno-error=return-type
CFLAGS+= -Wno-error=unused-parameter
CFLAGS+= -Wno-error=unused-but-set-variable
CFLAGS+= -Wno-error=invalid-noreturn
CFLAGS+= -Wno-error=format
CFLAGS+= -Wno-error=incompatible-pointer-types
CFLAGS+= -Wno-error=unused-function
CFLAGS+= -Wno-error=strict-prototypes
CFLAGS+= -Wno-error=deprecated-non-prototype
CFLAGS+= -Wno-error=pointer-to-int-cast

SRCS=	xpc_dictionary.c \
	xpc_misc.c \
	xpc_type.c \
	xpc_array.c \
	xpc_connection.c \
	subr_nvlist.c \
	subr_nvpair.c

LIBADD=	BlocksRuntime dispatch launch mach bsm nv sbuf

.if defined(XPC_CONSUMER_FIXTURE)
CFLAGS+= -DXPC_CONSUMER_TESTING
.PATH: ${SRCTOP}/tests/lib/libxpc
SRCS+= coordination.c
.endif

.if defined(LIB)
INCSDIR= ${INCLUDEDIR}/xpc
INCS=	activity.h \
	module.modulemap \
	base.h \
	connection.h \
	debug.h \
	endpoint.h \
	launchd.h \
	xpc.h
.endif

.include <bsd.lib.mk>
