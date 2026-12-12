TESTSDIR=	${TESTSBASE}/usr.sbin/mdnsd
KYUAFILE=	yes
SCRIPTS+=	mdnsd_test
SCRIPTSDIR=	${TESTSDIR}
CLEANFILES+=	${SCRIPTS}
ZIG?=		zig
ZIG_SYSROOT?=	${SYSROOT}
ATF_C_ARCHIVE?=	${OBJTOP}/lib/atf/libatf-c/libprivateatf-c.a

mdnsd_test: ${.CURDIR}/mdnsd.zig ${.CURDIR}/dns_sd_lines.zig ${.CURDIR}/credentials.zig
	${ZIG} build-exe ${.CURDIR}/mdnsd.zig ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc \
	    --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -I${SRCTOP}/contrib/atf \
	    -femit-bin=${.TARGET}

.include <bsd.test.mk>
