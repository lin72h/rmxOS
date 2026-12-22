TESTSDIR= ${TESTSBASE}/lib/libxpc
KYUAFILE= yes
# Five programs link the hooks of the XPC_CONSUMER_FIXTURE library
# (coordination.c, libxpc_fixture.so.5), which the world does not build.
# Build them only when the caller names that library in XPC_SO.
.if defined(XPC_SO)
SCRIPTS+= xpc_receive_test
SCRIPTS+= receive_pending_test
SCRIPTS+= raw_drop_test
SCRIPTS+= decode_lifetime_test
SCRIPTS+= peer_reference_test
.endif
SCRIPTS+= object_model_test stage_a_test bsm_header_test
SCRIPTS+= ool_limit_test
SCRIPTS+= endpoint_listener_test
SCRIPTS+= reply_right_test
SCRIPTS+= pack_release_test
SCRIPTS+= large_message_test
SCRIPTS+= endpoint_message_test
CLEANFILES+= ${SCRIPTS}
SCRIPTSDIR= ${TESTSDIR}
ZIG?= zig
ZIG_SYSROOT?= ${SYSROOT}
ATF_C_ARCHIVE?= ${SYSROOT}/usr/lib/libprivateatf-c.a
XPC_SO?= ${SYSROOT}/usr/lib/libxpc.so.5
XPC_TEST_RPATH?= /usr/tests/lib/libxpc/lib
# The product library by its soname, for programs with no run path; XPC_SO
# may name the consumer fixture instead.
XPC_LIB_SO?= ${SYSROOT}/usr/lib/libxpc.so.5
raw_drop_test: ${.CURDIR}/raw_drop.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_SO} ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libnv.so ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc \
	    --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -idirafter ${SYSROOT}/usr/include/apple -I${SRCTOP}/contrib/atf \
	    -I${SRCTOP}/sys -I${SRCTOP}/lib/libxpc -I${.CURDIR} -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
object_model_test: ${.CURDIR}/object_model.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc \
	    --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -idirafter ${SYSROOT}/usr/include/apple -I${SRCTOP}/contrib/atf \
	    -I${SRCTOP}/sys -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
decode_lifetime_test: ${.CURDIR}/decode_lifetime.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_SO} ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc \
	    --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -idirafter ${SYSROOT}/usr/include/apple -I${SRCTOP}/contrib/atf \
	    -I${SRCTOP}/sys -I${SRCTOP}/lib/libxpc -I${.CURDIR} -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
stage_a_test: ${.CURDIR}/stage_a.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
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
reply_right_test: ${.CURDIR}/reply_right.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_LIB_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/liblaunch.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -femit-bin=${.TARGET}
pack_release_test: ${.CURDIR}/pack_release.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_LIB_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -femit-bin=${.TARGET}
peer_reference_test: ${.CURDIR}/peer_reference.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
large_message_test: ${.CURDIR}/large_message.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_LIB_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -femit-bin=${.TARGET}
endpoint_message_test: ${.CURDIR}/endpoint_message.zig
	${ZIG} build-exe ${.ALLSRC} ${XPC_LIB_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/libBlocksRuntime.so \
	    ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include \
	    -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -femit-bin=${.TARGET}
xpc_receive_test: ${.CURDIR}/xpc_receive.zig ${.CURDIR}/reconnect.zig
	${ZIG} build-exe ${.CURDIR}/xpc_receive.zig ${XPC_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/usr/lib/liblaunch.so.5 ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
.include <bsd.test.mk>

receive_pending_test: ${.CURDIR}/receive_pending.zig
	${ZIG} build-exe ${.CURDIR}/receive_pending.zig ${XPC_SO} ${SYSROOT}/usr/lib/libdispatch.so.5 ${SYSROOT}/usr/lib/libmach.so.5 ${SYSROOT}/lib/libthr.so.3 ${ATF_C_ARCHIVE} -target x86_64-freebsd -lc --sysroot ${ZIG_SYSROOT} -I${SYSROOT}/usr/include -I${SRCTOP}/contrib/atf -I${SRCTOP}/sys -rpath ${XPC_TEST_RPATH} -femit-bin=${.TARGET}
