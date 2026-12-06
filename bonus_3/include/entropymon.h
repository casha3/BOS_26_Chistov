/* SPDX-License-Identifier: GPL-2.0 */
/*
 * entropymon.h - общий интерфейс модуля ядра entropymon и утилит.
 */
#ifndef ENTROPYMON_H
#define ENTROPYMON_H

#include <linux/types.h>
#include <linux/ioctl.h>

#define EM_PATH_MAX		512
#define EM_COMM_LEN		16
#define EM_EVENT_PATH_MAX	256

/* флаги события */
#define EM_F_BASELINE_UNKNOWN	0x00000001
#define EM_F_TRUNCATED		0x00000002
#define EM_F_LOGGED		0x00000004
#define EM_F_WATCHED		0x00000008

struct em_event {
	__u64 ts_ns;		/* время события, ns от epoch */
	__u32 pid;		/* TID */
	__u32 tgid;		/* PID процесса */
	__u32 uid;
	__u16 h_before;		/* энтропия до, сотые доли бита */
	__u16 h_after;		/* энтропия после, сотые доли бита */
	__u32 flags;
	__u64 bytes;		/* запрошено к записи */
	__u64 offset;
	__u64 dev;
	__u64 ino;
	char  comm[EM_COMM_LEN];
	char  path[EM_EVENT_PATH_MAX];
};

struct em_stats {
	__u64 analyzed;		/* проанализировано записей */
	__u64 events;		/* отправлено событий */
	__u64 dropped;		/* потеряно (кольцо/память) */
	__u64 states;		/* записей в таблице inode */
	__u64 watched;		/* наблюдаемых inode */
	__u64 bytes;		/* проанализировано байт */
};

struct em_path {
	char path[EM_PATH_MAX];
};

#define EM_IOC_MAGIC		'E'

#define EM_IOC_SET_THRESHOLD	_IOW(EM_IOC_MAGIC, 1, __u32)
#define EM_IOC_SET_DELTA	_IOW(EM_IOC_MAGIC, 2, __u32)
#define EM_IOC_SET_BLOCK	_IOW(EM_IOC_MAGIC, 3, __u32)
#define EM_IOC_ADD_BASELINE	_IOW(EM_IOC_MAGIC, 4, struct em_path)
#define EM_IOC_START		_IO(EM_IOC_MAGIC, 5)
#define EM_IOC_STOP		_IO(EM_IOC_MAGIC, 6)
#define EM_IOC_CLEAR		_IO(EM_IOC_MAGIC, 7)
#define EM_IOC_GET_STATS	_IOR(EM_IOC_MAGIC, 8, struct em_stats)
#define EM_IOC_SET_LOG_ALL	_IOW(EM_IOC_MAGIC, 9, __u32)
#define EM_IOC_ADD_WATCH	_IOW(EM_IOC_MAGIC, 10, struct em_path)

#endif /* ENTROPYMON_H */
