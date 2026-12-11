# The DNS Service Discovery client library from Apple's mDNSResponder,
# built as mDNSPosix/Makefile builds it for os=freebsd.

MDNS=	${SRCTOP}/contrib/mDNSResponder
.PATH:	${MDNS}/mDNSShared

LIB=	dns_sd
SHLIB_MAJOR= 1
SRCS=	dnssd_clientlib.c dnssd_clientstub.c dnssd_ipc.c dnssd_errstring.c
INCS=	dns_sd.h

.include "${SRCTOP}/usr.sbin/mdnsd/Makefile.mdns"

.include <bsd.lib.mk>
