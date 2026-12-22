.MAIN: all
TESTSDIR= ${TESTSBASE}/lib/libxpc
KYUAFILE= yes
# The programs that name XPC_SO link libxpc_fixture.so.5, libxpc with the
# hooks of coordination.c. fixture/ builds and installs it; a caller that
# names another in XPC_SO has built it already.
.if !defined(XPC_SO)
SUBDIR+= fixture
XPC_SO= ${.OBJDIR}/fixture/libxpc_fixture.so.5
# The subdirectory comes first in a parallel make, and finds nothing left to
# do after this rule in a serial one.
.ORDER: all_subdir_${DIRPRFX}fixture ${XPC_SO}
${XPC_SO}:
	${_+_}cd ${.CURDIR}/fixture && ${MAKE} all
.endif
SCRIPTS+= xpc_receive_test
SCRIPTS+= receive_pending_test
SCRIPTS+= raw_drop_test
SCRIPTS+= decode_lifetime_test
SCRIPTS+= peer_reference_test
SCRIPTS+= object_model_test stage_a_test bsm_header_test
SCRIPTS+= ool_limit_test
SCRIPTS+= endpoint_listener_test
SCRIPTS+= reply_right_test
SCRIPTS+= pack_release_test
SCRIPTS+= large_message_test
SCRIPTS+= endpoint_message_test
CLEANFILES+= ${SCRIPTS}
SCRIPTSDIR= ${TESTSDIR}
# BSD.tests.dist does not have this directory: make it before its files.
_scriptsinstall: installdirs
.ORDER: installdirs ${SCRIPTS:S/^/_SCRIPTSINS_/}
ZIG?= zig
ZIG_SYSROOT?= ${SYSROOT}
ATF_C_ARCHIVE?= ${SYSROOT}/usr/lib/libprivateatf-c.a
XPC_TEST_RPATH?= /usr/tests/lib/libxpc/lib
# The product library by its soname, for programs with no run path.
XPC_LIB_SO?= ${SYSROOT}/usr/lib/libxpc.so.5
raw_drop_test: ${.CURDIR}/raw_drop.zig ${XPC_SO}
	${ZIG} build-exe ${.ALLSRC} ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libnv.so ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc \
	    --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -idirafter ${SYSROOT}/usr/include/apple -I${SRCTOP}/contrib/atf \
	    -I${SRCTOP}/sys -I${SRCTOP}/lib/libxpc -I${.CURDIR} -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
object_model_test: ${.CURDIR}/object_model.zig ${XPC_SO}
	${ZIG} build-exe ${.ALLSRC} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc \
	    --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -idirafter ${SYSROOT}/usr/include/apple -I${SRCTOP}/contrib/atf \
	    -I${SRCTOP}/sys -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
decode_lifetime_test: ${.CURDIR}/decode_lifetime.zig ${.CURDIR}/job.zig ${XPC_SO}
	${ZIG} build-exe ${.ALLSRC:N*/job.zig} ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc \
	    --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -idirafter ${SYSROOT}/usr/include/apple -I${SRCTOP}/contrib/atf \
	    -I${SRCTOP}/sys -I${SRCTOP}/lib/libxpc -I${.CURDIR} -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
stage_a_test: ${.CURDIR}/stage_a.zig ${.CURDIR}/job.zig ${XPC_SO}
	${ZIG} build-exe ${.ALLSRC:N*/job.zig} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/usr/lib/libbsm.so.3 ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc \
	    --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -idirafter ${SYSROOT}/usr/include/apple -I${SRCTOP}/contrib/atf \
	    -I${SRCTOP}/sys -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
bsm_header_test: ${.CURDIR}/bsm_header.zig
	${ZIG} build-exe ${.ALLSRC} ${SYSROOT}/usr/lib/libbsm.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc \
	    --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -I${SRCTOP}/contrib/atf -femit-bin=${.TARGET}
ool_limit_test: ${.CURDIR}/ool_limit.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_LIB_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -femit-bin=${.TARGET}
endpoint_listener_test: ${.CURDIR}/endpoint_listener.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_LIB_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -femit-bin=${.TARGET}
reply_right_test: ${.CURDIR}/reply_right.zig ${.CURDIR}/job.zig
	${ZIG} build-exe ${.ALLSRC:N*/job.zig} ${XPC_LIB_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/liblaunch.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -femit-bin=${.TARGET}
pack_release_test: ${.CURDIR}/pack_release.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_LIB_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -femit-bin=${.TARGET}
peer_reference_test: ${.CURDIR}/peer_reference.zig ${XPC_SO}
	${ZIG} build-exe ${.ALLSRC} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
large_message_test: ${.CURDIR}/large_message.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_LIB_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -femit-bin=${.TARGET}
endpoint_message_test: ${.CURDIR}/endpoint_message.zig ${.CURDIR}/job.zig
	${ZIG} build-exe ${.ALLSRC:N*/job.zig} ${XPC_LIB_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -femit-bin=${.TARGET}
xpc_receive_test: ${.CURDIR}/xpc_receive.zig ${.CURDIR}/reconnect.zig ${XPC_SO}
	${ZIG} build-exe ${.CURDIR}/xpc_receive.zig ${XPC_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/liblaunch.so.5 ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
.include <bsd.test.mk>

receive_pending_test: ${.CURDIR}/receive_pending.zig ${XPC_SO}
	${ZIG} build-exe ${.CURDIR}/receive_pending.zig ${XPC_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
