/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note */
#ifndef __ASM_AUXVEC_H
#define __ASM_AUXVEC_H

/* VDSO location */
#define AT_SYSINFO_EHDR	33

/*
 * Userspace address of the per-chip id page (0 if unavailable).
 * Private arch value chosen well clear of the generic AT_* range.
 */
#define AT_CHIPID	0x2000

/*
 * Number of ARCH_DLINFO entries; sizes mm->saved_auxv.
 * Max of: AT_SYSINFO_EHDR (VDSO builds) + AT_CHIPID = 2.
 */
#define AT_VECTOR_SIZE_ARCH	2

#endif
