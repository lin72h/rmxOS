# Apple's mDNSResponder POSIX daemon: the machine answers as
# <hostname>.local and serves DNS-SD clients on /var/run/mdnsd.

.include <src.opts.mk>

MDNS=	${SRCTOP}/contrib/mDNSResponder
.PATH:	${MDNS}/mDNSPosix ${MDNS}/mDNSCore ${MDNS}/mDNSShared \
	${MDNS}/mDNSShared/utilities ${MDNS}/DSO

PROG=	mdnsd
MAN=	mdnsd.8
SRCS=	PosixDaemon.c mDNSPosix.c mDNSUNP.c \
	mDNS.c DNSDigest.c uDNS.c DNSCommon.c \
	uds_daemon.c mDNSDebug.c dnssd_ipc.c GenLinkedList.c \
	PlatformCommon.c ClientRequests.c dnssd_clientshim.c \
	dso.c dso-transport.c \
	mdns_addr_tailq.c misc_utilities.c

.include "${.CURDIR}/Makefile.mdns"

# The manual page is mDNSResponder.8 under the name the daemon has here.
CLEANFILES+=	mdnsd.8
mdnsd.8: mDNSResponder.8
	cp ${.ALLSRC} ${.TARGET}

FILESGROUPS+=	LAUNCHD
LAUNCHD=	org.rmxos.mdnsd.plist
LAUNCHDDIR=	/etc/launchd.d
LAUNCHDMODE=	0644

HAS_TESTS=
SUBDIR.${MK_TESTS}+= tests

.include <bsd.prog.mk>
