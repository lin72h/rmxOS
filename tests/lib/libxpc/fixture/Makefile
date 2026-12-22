# libxpc with the hooks of ../coordination.c, for the test programs that name
# it (XPC_SO in ../Makefile): lib/libxpc's own sources and flags, under a name
# and SONAME of its own, so it is never taken for the system library.
SHLIB_NAME=	libxpc_fixture.so.5
SHLIBDIR=	${TESTSBASE}/lib/libxpc/lib
LIBDIR=		${SHLIBDIR}
DIRS+=		SHLIBDIR
SHLIBDIRPACKAGE= tests
PACKAGE=	tests
NO_DEV_PACKAGE=
MK_DEBUG_FILES=	no
XPC_CONSUMER_FIXTURE= yes

.MAIN: all
_libinstall: installdirs

.include <bsd.own.mk>
.include "${SRCTOP}/lib/libxpc/Makefile"
