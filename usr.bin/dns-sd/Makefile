# Apple's DNS Service Discovery command line client.

MDNS=	${SRCTOP}/contrib/mDNSResponder
.PATH:	${MDNS}/Clients ${MDNS}/mDNSShared

PROG=	dns-sd
SRCS=	dns-sd.c ClientCommon.c
MAN=	dns-sd.1
LIBADD=	dns_sd

.include "${SRCTOP}/usr.sbin/mdnsd/Makefile.mdns"

.include <bsd.prog.mk>
