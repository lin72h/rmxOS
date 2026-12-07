/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 2026 Defenso
 */

#ifndef _LINUXKPI_LINUX_PCI_P2PDMA_H_
#define	_LINUXKPI_LINUX_PCI_P2PDMA_H_

#include <linux/pci.h>

struct device;

/*
 * PCI peer-to-peer DMA is not supported by LinuxKPI; return negative distance
 * just like Linux when CONFIG_PCI_P2PDMA is disabled.
 */
static inline int
pci_p2pdma_distance_many(struct pci_dev *provider, struct device **clients,
    int num_clients, bool verbose)
{
	return (-1);
}

static inline int
pci_p2pdma_distance(struct pci_dev *provider, struct device *client,
    bool verbose)
{
	return (pci_p2pdma_distance_many(provider, &client, 1, verbose));
}

#endif	/* _LINUXKPI_LINUX_PCI_P2PDMA_H_ */
