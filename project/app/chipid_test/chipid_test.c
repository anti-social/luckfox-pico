/*
 * chipid_test - read the per-chip id the kernel exposes through the
 * AT_CHIPID aux-vector entry (installed for every process by
 * arch/arm/kernel/process.c, populated from OTP by
 * drivers/soc/rockchip/rockchip-cpuinfo.c). Falls back to mmap()ing
 * /dev/chipid when the aux-vector entry is not present.
 *
 * uClibc builds may lack getauxval(), so the aux vector is read directly
 * from the envp handed to main() - captured before anything can relocate
 * environ (e.g. a setenv() that moves it onto the heap).
 */
#include <stdint.h>
#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <elf.h>

#ifndef AT_CHIPID
#define AT_CHIPID 0x2000	/* must match the kernel uapi value */
#endif
#ifndef AT_NULL
#define AT_NULL 0
#endif

/* Page layout written by the kernel driver. */
#define CHIPID_OFF_RAW		0x00	/* 16-byte raw OTP unique id */
#define CHIPID_OFF_SERIAL_LO	0x10	/* u32 crc serial low  (NO_GKI)  */
#define CHIPID_OFF_SERIAL_HI	0x14	/* u32 crc serial high (NO_GKI)  */

/* Scan the aux vector the kernel placed on the stack right after envp. */
static unsigned long auxv_lookup(char **envp, unsigned long type)
{
	char **p = envp;
	Elf32_auxv_t *a;

	if (!p)
		return 0;
	while (*p)			/* skip the environment strings */
		p++;
	for (a = (Elf32_auxv_t *)(p + 1); a->a_type != AT_NULL; a++)
		if (a->a_type == type)
			return a->a_un.a_val;
	return 0;
}

/* Fallback path: map the same page from the /dev/chipid misc device. */
static const volatile uint8_t *map_devnode(void)
{
	void *p;
	int fd = open("/dev/chipid", O_RDONLY);

	if (fd < 0)
		return NULL;
	p = mmap(NULL, 4096, PROT_READ, MAP_SHARED, fd, 0);
	close(fd);
	return (p == MAP_FAILED) ? NULL : p;
}

int main(int argc, char **argv, char **envp)
{
	const volatile uint8_t *id =
		(const volatile uint8_t *)auxv_lookup(envp, AT_CHIPID);
	const char *src = "AT_CHIPID";
	uint32_t lo, hi;
	int i;

	(void)argc;
	(void)argv;

	if (!id) {
		fprintf(stderr,
			"chipid_test: not available via aux vector\n");
		id = map_devnode();
		src = "/dev/chipid";
	}
	if (!id) {
		fprintf(stderr,
			"chipid_test: not available via /dev/chipid\n");
		return 1;
	}

	printf("source : %s\n", src);

	printf("chipid : ");
	for (i = 0; i < 16; i++)
		printf("%02x", id[CHIPID_OFF_RAW + i]);
	printf("\n");

	lo = *(const volatile uint32_t *)(id + CHIPID_OFF_SERIAL_LO);
	hi = *(const volatile uint32_t *)(id + CHIPID_OFF_SERIAL_HI);
	printf("serial : %08x%08x\n", hi, lo);

	return 0;
}
