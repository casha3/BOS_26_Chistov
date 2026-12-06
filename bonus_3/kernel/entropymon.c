// SPDX-License-Identifier: GPL-2.0
/*
 * entropymon.c - мониторинг операций записи в файлы и обнаружение
 * аномального роста энтропии Шеннона (признак шифрования).
 *
 * Точка перехвата: kprobe на vfs_write(). В обработчике копируется
 * записываемый пользовательский буфер (copy_from_user_nofault),
 * энтропия считается целочисленно (Q16, без FPU), состояние хранится
 * по (dev, ino). События отдаются через /dev/entropymon (kfifo + poll).
 *
 * Модуль рассчитан на ядра Linux 5.10 и 6.1 (Astra Linux SE 1.7).
 */

#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/init.h>
#include <linux/kprobes.h>
#include <linux/uaccess.h>
#include <linux/fs.h>
#include <linux/file.h>
#include <linux/namei.h>
#include <linux/miscdevice.h>
#include <linux/kfifo.h>
#include <linux/slab.h>
#include <linux/vmalloc.h>
#include <linux/percpu.h>
#include <linux/spinlock.h>
#include <linux/workqueue.h>
#include <linux/hash.h>
#include <linux/list.h>
#include <linux/ktime.h>
#include <linux/cred.h>
#include <linux/sched.h>
#include <linux/poll.h>
#include <linux/wait.h>
#include <linux/atomic.h>
#include <linux/limits.h>
#include <linux/string.h>
#include <linux/dcache.h>
#include <linux/version.h>

#include "entropymon.h"

#define EM_NAME			"entropymon"
#define EM_BLOCK_MAX		32768
#define EM_MIN_ANALYZE		64
#define EM_BUCKETS		4096
#define EM_MAX_STATES		65536
#define EM_FIFO_EVENTS		1024
#define EM_EVENT_RL_NS		(NSEC_PER_SEC)

/* ----------------------------- параметры ----------------------------- */

static unsigned int threshold = 750;	/* 7.50 бит/байт */
static unsigned int delta = 150;	/* 1.50 бит/байт */
static unsigned int block_size = 4096;
static bool log_all;

module_param(threshold, uint, 0644);
MODULE_PARM_DESC(threshold, "Порог абсолютной энтропии в сотых долях бита (750 = 7.50)");
module_param(delta, uint, 0644);
MODULE_PARM_DESC(delta, "Минимальный рост энтропии в сотых долях бита (150 = 1.50)");
module_param(block_size, uint, 0644);
MODULE_PARM_DESC(block_size, "Размер анализируемого блока в байтах");
module_param(log_all, bool, 0644);
MODULE_PARM_DESC(log_all, "Отдавать все проанализированные записи, а не только тревоги");

/* ----------------------------- статистика ---------------------------- */

static struct {
	atomic64_t analyzed;
	atomic64_t events;
	atomic64_t dropped;
	atomic64_t states;
	atomic64_t watched;
	atomic64_t bytes;
} em_stats;

/* ----------------------------- состояние ----------------------------- */

struct em_state {
	struct hlist_node node;
	u64 dev;
	u64 ino;
	u16 h_before;		/* сотые доли бита */
	u16 h_last;
	u8 watched;
	u8 baseline_ok;
	u64 last_seen_ns;
	u64 last_event_ns;
};

struct em_bucket {
	spinlock_t lock;
	struct hlist_head head;
};

struct em_work {
	struct work_struct work;
	struct file *file;
	struct em_event ev;
	char pathbuf[PATH_MAX];
};

static struct em_bucket *em_buckets;
static struct kmem_cache *em_state_cache;
static struct kmem_cache *em_work_cache;
static struct workqueue_struct *em_wq;
static u8 __percpu *em_scratch;

static struct kfifo em_fifo;
static bool em_fifo_ready;
static DEFINE_SPINLOCK(em_fifo_lock);
static DECLARE_WAIT_QUEUE_HEAD(em_wait);
static atomic_t em_started = ATOMIC_INIT(0);
static bool em_shutdown;

/* ----------------------------- энтропия ------------------------------ */

/*
 * log2(1 + i/256) * 65536, i = 0..255.
 * Позволяет вычислять log2(v) в Q16 как ilog2(v) + табличная дробь.
 */
static const u16 em_log2_frac[256] = {
	0, 369, 736, 1102, 1466, 1829, 2190, 2551,
	2909, 3267, 3623, 3978, 4331, 4683, 5034, 5384,
	5732, 6079, 6425, 6769, 7112, 7454, 7795, 8134,
	8473, 8810, 9146, 9480, 9814, 10146, 10477, 10807,
	11136, 11464, 11791, 12116, 12440, 12764, 13086, 13407,
	13727, 14046, 14363, 14680, 14996, 15310, 15624, 15937,
	16248, 16559, 16868, 17177, 17484, 17791, 18096, 18401,
	18704, 19007, 19308, 19609, 19909, 20207, 20505, 20802,
	21098, 21393, 21687, 21980, 22272, 22564, 22854, 23144,
	23433, 23720, 24007, 24293, 24579, 24863, 25146, 25429,
	25711, 25992, 26272, 26551, 26830, 27108, 27384, 27660,
	27936, 28210, 28484, 28757, 29029, 29300, 29571, 29840,
	30109, 30378, 30645, 30912, 31178, 31443, 31707, 31971,
	32234, 32496, 32758, 33019, 33279, 33538, 33797, 34055,
	34312, 34569, 34825, 35080, 35334, 35588, 35841, 36094,
	36346, 36597, 36847, 37097, 37346, 37595, 37842, 38090,
	38336, 38582, 38827, 39072, 39316, 39559, 39802, 40044,
	40286, 40527, 40767, 41006, 41246, 41484, 41722, 41959,
	42196, 42432, 42667, 42902, 43137, 43370, 43603, 43836,
	44068, 44300, 44530, 44761, 44990, 45220, 45448, 45676,
	45904, 46131, 46357, 46583, 46809, 47034, 47258, 47482,
	47705, 47928, 48150, 48372, 48593, 48813, 49034, 49253,
	49472, 49691, 49909, 50127, 50344, 50560, 50776, 50992,
	51207, 51422, 51636, 51850, 52063, 52276, 52488, 52700,
	52911, 53122, 53332, 53542, 53751, 53960, 54169, 54377,
	54584, 54791, 54998, 55204, 55410, 55615, 55820, 56025,
	56229, 56432, 56635, 56838, 57040, 57242, 57443, 57644,
	57845, 58045, 58245, 58444, 58643, 58841, 59039, 59237,
	59434, 59631, 59827, 60023, 60219, 60414, 60609, 60803,
	60997, 61190, 61384, 61576, 61769, 61961, 62152, 62343,
	62534, 62725, 62915, 63104, 63294, 63483, 63671, 63859,
	64047, 64234, 64421, 64608, 64794, 64980, 65166, 65351,
};

static u32 em_log2_q16(u32 v)
{
	unsigned int l, idx;

	if (v <= 1)
		return 0;
	l = ilog2(v);
	idx = (u32)((((u64)(v - (1u << l))) << 8) >> l);
	if (idx > 255)
		idx = 255;
	return (l << 16) + em_log2_frac[idx];
}

/* Энтропия блока в Q16 (бит/байт * 65536). */
static u32 em_entropy_q16(const u8 *data, u32 len)
{
	u32 cnt[256];
	u64 sum = 0;
	u32 i, h;

	if (!len)
		return 0;

	memset(cnt, 0, sizeof(cnt));
	for (i = 0; i < len; i++)
		cnt[data[i]]++;

	for (i = 0; i < 256; i++) {
		if (cnt[i])
			sum += (u64)cnt[i] * em_log2_q16(cnt[i]);
	}

	h = em_log2_q16(len) - (u32)(sum / len);
	if (h > (8u << 16))
		h = 8u << 16;
	return h;
}

static u16 em_h100(u32 q16)
{
	return (u16)((((u64)q16) * 100 + 32768) >> 16);
}

/* ----------------------------- таблица inode ------------------------- */

static inline u32 em_hash(u64 dev, u64 ino)
{
	u64 x = dev * 0x9E3779B97F4A7C15ULL ^ ino * 0xC2B2AE3D27D4EB4FULL;

	x ^= x >> 33;
	x *= 0xff51afd7ed558ccdULL;
	x ^= x >> 33;
	return (u32)x & (EM_BUCKETS - 1);
}

static inline struct em_bucket *em_bucket_for(u64 dev, u64 ino)
{
	return &em_buckets[em_hash(dev, ino)];
}

/*
 * Найти состояние; при create=1 создать новое.
 * Состояния не освобождаются до выгрузки модуля, поэтому указатель
 * можно безопасно использовать после снятия блокировки (поля меняются
 * только под блокировкой бакета).
 */
static struct em_state *em_get_state(u64 dev, u64 ino, bool create)
{
	struct em_bucket *b = em_bucket_for(dev, ino);
	struct em_state *st;

	spin_lock_bh(&b->lock);
	hlist_for_each_entry(st, &b->head, node) {
		if (st->dev == dev && st->ino == ino) {
			spin_unlock_bh(&b->lock);
			return st;
		}
	}
	spin_unlock_bh(&b->lock);

	if (!create)
		return NULL;

	st = kmem_cache_alloc(em_state_cache, GFP_ATOMIC);
	if (!st)
		return NULL;
	memset(st, 0, sizeof(*st));
	st->dev = dev;
	st->ino = ino;

	spin_lock_bh(&b->lock);
	{
		struct em_state *dup;

		hlist_for_each_entry(dup, &b->head, node) {
			if (dup->dev == dev && dup->ino == ino) {
				spin_unlock_bh(&b->lock);
				kmem_cache_free(em_state_cache, st);
				return dup;
			}
		}
		if (atomic64_read(&em_stats.states) >= EM_MAX_STATES) {
			spin_unlock_bh(&b->lock);
			kmem_cache_free(em_state_cache, st);
			return NULL;
		}
		hlist_add_head(&st->node, &b->head);
		atomic64_inc(&em_stats.states);
	}
	spin_unlock_bh(&b->lock);

	return st;
}

/* ----------------------------- отправка ------------------------------ */

static void em_push_event(struct em_event *ev)
{
	unsigned long flags;
	unsigned int n;

	spin_lock_irqsave(&em_fifo_lock, flags);
	n = kfifo_in(&em_fifo, ev, sizeof(*ev));
	spin_unlock_irqrestore(&em_fifo_lock, flags);

	if (n == sizeof(*ev)) {
		atomic64_inc(&em_stats.events);
		wake_up_interruptible(&em_wait);
	} else {
		atomic64_inc(&em_stats.dropped);
	}
}

static void em_work_fn(struct work_struct *work)
{
	struct em_work *w = container_of(work, struct em_work, work);
	char *p;

	p = d_path(&w->file->f_path, w->pathbuf, PATH_MAX);
	if (IS_ERR(p)) {
		strscpy(w->ev.path, "<d_path failed>", sizeof(w->ev.path));
	} else {
		size_t len = strlen(p);

		if (len >= sizeof(w->ev.path)) {
			len = sizeof(w->ev.path) - 1;
			w->ev.flags |= EM_F_TRUNCATED;
		}
		memcpy(w->ev.path, p, len);
		w->ev.path[len] = '\0';
	}

	em_push_event(&w->ev);
	fput(w->file);
	kmem_cache_free(em_work_cache, w);
}

static void em_queue_event(struct file *file, struct em_event *ev)
{
	struct em_work *w;

	w = kmem_cache_alloc(em_work_cache, GFP_ATOMIC);
	if (!w) {
		atomic64_inc(&em_stats.dropped);
		return;
	}

	get_file(file);
	w->file = file;
	w->ev = *ev;
	INIT_WORK(&w->work, em_work_fn);
	queue_work(em_wq, &w->work);
}

/* ----------------------------- kprobe --------------------------------- */

#if defined(CONFIG_X86_64)
#define EM_PARM1(r) ((unsigned long)(r)->di)
#define EM_PARM2(r) ((unsigned long)(r)->si)
#define EM_PARM3(r) ((unsigned long)(r)->dx)
#define EM_PARM4(r) ((unsigned long)(r)->cx)
#elif defined(CONFIG_ARM64)
#define EM_PARM1(r) ((unsigned long)(r)->regs[0])
#define EM_PARM2(r) ((unsigned long)(r)->regs[1])
#define EM_PARM3(r) ((unsigned long)(r)->regs[2])
#define EM_PARM4(r) ((unsigned long)(r)->regs[3])
#else
#error "entropymon: архитектура не поддерживается"
#endif

static int em_pre_handler(struct kprobe *p, struct pt_regs *regs)
{
	struct file *file = (struct file *)EM_PARM1(regs);
	const char __user *ubuf = (const char __user *)EM_PARM2(regs);
	size_t count = (size_t)EM_PARM3(regs);
	loff_t *ppos = (loff_t *)EM_PARM4(regs);
	struct inode *inode;
	struct em_state *st;
	struct em_bucket *b;
	struct em_event ev;
	struct timespec64 ts;
	char *scratch;
	u64 dev, ino, now_ns;
	u32 len, nread, h_q16;
	u16 h100, h_before;
	bool known, susp, emit;
	ssize_t notcopied;

	if (!atomic_read(&em_started) || em_shutdown)
		return 0;

	if (!file || !ubuf || !count)
		return 0;

	inode = file_inode(file);
	if (!inode || !S_ISREG(inode->i_mode))
		return 0;

	dev = (u64)inode->i_sb->s_dev;
	ino = (u64)inode->i_ino;

	st = em_get_state(dev, ino, false);
	if (!st || !READ_ONCE(st->watched))
		return 0;

	if (count < EM_MIN_ANALYZE)
		return 0;

	len = (u32)min_t(size_t, count, block_size);
	len = min_t(u32, len, EM_BLOCK_MAX);
	if (len < EM_MIN_ANALYZE)
		return 0;

	if (!access_ok(ubuf, len))
		return 0;

	scratch = this_cpu_ptr(em_scratch);
	notcopied = copy_from_user_nofault(scratch, ubuf, len);
	nread = (notcopied < 0) ? 0 : len - (u32)notcopied;
	if (nread < EM_MIN_ANALYZE)
		return 0;

	h_q16 = em_entropy_q16((const u8 *)scratch, nread);
	h100 = em_h100(h_q16);

	ktime_get_real_ts64(&ts);
	now_ns = (u64)ts.tv_sec * NSEC_PER_SEC + (u64)ts.tv_nsec;

	b = em_bucket_for(dev, ino);
	spin_lock_bh(&b->lock);
	known = READ_ONCE(st->baseline_ok) != 0;
	h_before = READ_ONCE(st->h_before);

	if (!known)
		susp = (h100 >= threshold);
	else
		susp = (h100 >= threshold) &&
		       ((u32)h100 >= (u32)h_before + delta);

	emit = false;
	if (susp) {
		if (now_ns - st->last_event_ns >= EM_EVENT_RL_NS ||
		    st->last_event_ns == 0) {
			st->last_event_ns = now_ns;
			emit = true;
		}
	}
	if (log_all)
		emit = true;

	WRITE_ONCE(st->h_before, h100);
	WRITE_ONCE(st->h_last, h100);
	WRITE_ONCE(st->baseline_ok, 1);
	st->last_seen_ns = now_ns;
	spin_unlock_bh(&b->lock);

	atomic64_inc(&em_stats.analyzed);
	atomic64_add(nread, &em_stats.bytes);

	if (!emit)
		return 0;

	memset(&ev, 0, sizeof(ev));
	ev.ts_ns = now_ns;
	ev.pid = (u32)task_pid_nr(current);
	ev.tgid = (u32)task_tgid_nr(current);
	ev.uid = (u32)__kuid_val(current_uid());
	ev.h_before = h_before;
	ev.h_after = h100;
	ev.bytes = (u64)count;
	ev.offset = ppos ? (u64)READ_ONCE(*ppos) : (u64)file->f_pos;
	ev.dev = dev;
	ev.ino = ino;
	if (!known)
		ev.flags |= EM_F_BASELINE_UNKNOWN;
	if (log_all)
		ev.flags |= EM_F_LOGGED;
	ev.flags |= EM_F_WATCHED;
	memcpy(ev.comm, current->comm, sizeof(ev.comm) - 1);

	em_queue_event(file, &ev);
	return 0;
}

static struct kprobe em_kprobe = {
	.symbol_name = "vfs_write",
	.pre_handler = em_pre_handler,
};

/* ----------------------------- baseline ------------------------------- */

static int em_seed_file(const char *path)
{
	struct file *f;
	struct inode *inode;
	struct em_state *st;
	struct em_bucket *b;
	char *buf;
	loff_t pos = 0;
	ssize_t n;
	u32 h;
	unsigned long flags;
	int err = 0;

	f = filp_open(path, O_RDONLY, 0);
	if (IS_ERR(f))
		return PTR_ERR(f);

	inode = file_inode(f);
	if (!inode || !S_ISREG(inode->i_mode)) {
		err = -EINVAL;
		goto out_close;
	}

	buf = kvmalloc(block_size, GFP_KERNEL);
	if (!buf) {
		err = -ENOMEM;
		goto out_close;
	}

	n = kernel_read(f, buf, block_size, &pos);
	if (n < 0) {
		err = (int)n;
		goto out_free;
	}

	h = (n > 0) ? em_h100(em_entropy_q16((const u8 *)buf, (u32)n)) : 0;

	st = em_get_state((u64)inode->i_sb->s_dev, (u64)inode->i_ino, true);
	if (!st) {
		err = -ENOMEM;
		goto out_free;
	}

	b = em_bucket_for(st->dev, st->ino);
	spin_lock_irqsave(&b->lock, flags);
	st->h_before = (u16)h;
	st->h_last = (u16)h;
	st->baseline_ok = 1;
	if (!st->watched) {
		st->watched = 1;
		atomic64_inc(&em_stats.watched);
	}
	spin_unlock_irqrestore(&b->lock, flags);

out_free:
	kvfree(buf);
out_close:
	filp_close(f, NULL);
	return err;
}

/* ----------------------------- device --------------------------------- */

static int em_dev_open(struct inode *inode, struct file *filp)
{
	return 0;
}

static int em_dev_release(struct inode *inode, struct file *filp)
{
	return 0;
}

static ssize_t em_dev_read(struct file *filp, char __user *ubuf,
			   size_t len, loff_t *off)
{
	struct em_event ev;
	unsigned long flags;
	unsigned int n;

	if (len < sizeof(ev))
		return -EINVAL;

	for (;;) {
		if (kfifo_is_empty(&em_fifo)) {
			if (filp->f_flags & O_NONBLOCK)
				return -EAGAIN;
			if (wait_event_interruptible(em_wait,
					!kfifo_is_empty(&em_fifo) || em_shutdown))
				return -ERESTARTSYS;
		}

		spin_lock_irqsave(&em_fifo_lock, flags);
		n = kfifo_out(&em_fifo, &ev, sizeof(ev));
		spin_unlock_irqrestore(&em_fifo_lock, flags);

		if (n == sizeof(ev))
			break;
		if (em_shutdown)
			return 0;
	}

	if (copy_to_user(ubuf, &ev, sizeof(ev)))
		return -EFAULT;

	return sizeof(ev);
}

static __poll_t em_dev_poll(struct file *filp, struct poll_table_struct *wait)
{
	__poll_t mask = 0;

	poll_wait(filp, &em_wait, wait);
	if (!kfifo_is_empty(&em_fifo))
		mask |= EPOLLIN | EPOLLRDNORM;

	return mask;
}

static long em_dev_ioctl(struct file *filp, unsigned int cmd,
			 unsigned long arg)
{
	void __user *uarg = (void __user *)arg;
	u32 val;
	struct em_path *path;
	struct em_stats stats;
	int ret;

	if (_IOC_TYPE(cmd) != EM_IOC_MAGIC)
		return -ENOTTY;

	if (cmd != EM_IOC_GET_STATS && !capable(CAP_SYS_ADMIN))
		return -EPERM;

	switch (cmd) {
	case EM_IOC_SET_THRESHOLD:
		if (copy_from_user(&val, uarg, sizeof(val)))
			return -EFAULT;
		if (val > 800)
			return -EINVAL;
		WRITE_ONCE(threshold, val);
		return 0;

	case EM_IOC_SET_DELTA:
		if (copy_from_user(&val, uarg, sizeof(val)))
			return -EFAULT;
		if (val > 800)
			return -EINVAL;
		WRITE_ONCE(delta, val);
		return 0;

	case EM_IOC_SET_BLOCK:
		if (copy_from_user(&val, uarg, sizeof(val)))
			return -EFAULT;
		if (val < EM_MIN_ANALYZE || val > EM_BLOCK_MAX)
			return -EINVAL;
		WRITE_ONCE(block_size, val);
		return 0;

	case EM_IOC_SET_LOG_ALL:
		if (copy_from_user(&val, uarg, sizeof(val)))
			return -EFAULT;
		WRITE_ONCE(log_all, val != 0);
		return 0;

	case EM_IOC_ADD_BASELINE:
	case EM_IOC_ADD_WATCH:
		path = memdup_user(uarg, sizeof(*path));
		if (IS_ERR(path))
			return PTR_ERR(path);
		path->path[sizeof(path->path) - 1] = '\0';
		ret = em_seed_file(path->path);
		kfree(path);
		return ret;

	case EM_IOC_START:
		atomic_set(&em_started, 1);
		smp_mb();
		return 0;

	case EM_IOC_STOP:
		atomic_set(&em_started, 0);
		return 0;

	case EM_IOC_CLEAR:
		{
			int i;

			for (i = 0; i < EM_BUCKETS; i++) {
				struct em_state *st;
				struct em_bucket *b = &em_buckets[i];
				unsigned long flags;

				spin_lock_irqsave(&b->lock, flags);
				hlist_for_each_entry(st, &b->head, node) {
					st->h_before = 0;
					st->h_last = 0;
					st->baseline_ok = 0;
					st->watched = 0;
					st->last_event_ns = 0;
				}
				spin_unlock_irqrestore(&b->lock, flags);
			}
			atomic64_set(&em_stats.analyzed, 0);
			atomic64_set(&em_stats.events, 0);
			atomic64_set(&em_stats.dropped, 0);
			atomic64_set(&em_stats.watched, 0);
			atomic64_set(&em_stats.bytes, 0);
		}
		return 0;

	case EM_IOC_GET_STATS:
		memset(&stats, 0, sizeof(stats));
		stats.analyzed = atomic64_read(&em_stats.analyzed);
		stats.events = atomic64_read(&em_stats.events);
		stats.dropped = atomic64_read(&em_stats.dropped);
		stats.states = atomic64_read(&em_stats.states);
		stats.watched = atomic64_read(&em_stats.watched);
		stats.bytes = atomic64_read(&em_stats.bytes);
		if (copy_to_user(uarg, &stats, sizeof(stats)))
			return -EFAULT;
		return 0;

	default:
		return -ENOTTY;
	}
}

static const struct file_operations em_fops = {
	.owner = THIS_MODULE,
	.open = em_dev_open,
	.release = em_dev_release,
	.read = em_dev_read,
	.poll = em_dev_poll,
	.unlocked_ioctl = em_dev_ioctl,
	.llseek = no_llseek,
};

static struct miscdevice em_misc = {
	.minor = MISC_DYNAMIC_MINOR,
	.name = EM_NAME,
	.fops = &em_fops,
	.mode = 0600,
};

/* ----------------------------- init/exit ------------------------------ */

static void em_free_states(void)
{
	int i;

	if (!em_buckets)
		return;

	for (i = 0; i < EM_BUCKETS; i++) {
		struct em_state *st;
		struct hlist_node *tmp;
		struct em_bucket *b = &em_buckets[i];

		hlist_for_each_entry_safe(st, tmp, &b->head, node) {
			hlist_del(&st->node);
			kmem_cache_free(em_state_cache, st);
		}
	}
}

static int __init em_init(void)
{
	int i, ret;

	if (threshold > 800 || delta > 800)
		return -EINVAL;
	if (block_size < EM_MIN_ANALYZE || block_size > EM_BLOCK_MAX)
		return -EINVAL;

	em_buckets = kvcalloc(EM_BUCKETS, sizeof(*em_buckets), GFP_KERNEL);
	if (!em_buckets)
		return -ENOMEM;
	for (i = 0; i < EM_BUCKETS; i++) {
		spin_lock_init(&em_buckets[i].lock);
		INIT_HLIST_HEAD(&em_buckets[i].head);
	}

	em_state_cache = kmem_cache_create(EM_NAME "_state",
					   sizeof(struct em_state), 0, 0, NULL);
	if (!em_state_cache) {
		ret = -ENOMEM;
		goto err;
	}

	em_work_cache = kmem_cache_create(EM_NAME "_work",
					  sizeof(struct em_work), 0, 0, NULL);
	if (!em_work_cache) {
		ret = -ENOMEM;
		goto err;
	}

	em_scratch = __alloc_percpu(EM_BLOCK_MAX, 64);
	if (!em_scratch) {
		ret = -ENOMEM;
		goto err;
	}

	ret = kfifo_alloc(&em_fifo, EM_FIFO_EVENTS * sizeof(struct em_event),
			  GFP_KERNEL);
	if (ret)
		goto err;
	em_fifo_ready = true;

	em_wq = alloc_workqueue(EM_NAME, WQ_UNBOUND | WQ_MEM_RECLAIM, 0);
	if (!em_wq) {
		ret = -ENOMEM;
		goto err;
	}

	ret = misc_register(&em_misc);
	if (ret)
		goto err;

	ret = register_kprobe(&em_kprobe);
	if (ret) {
		pr_err(EM_NAME ": не удалось зарегистрировать kprobe на vfs_write: %d\n",
		       ret);
		misc_deregister(&em_misc);
		goto err;
	}

	pr_info(EM_NAME ": загружен, threshold=%u.%02u delta=%u.%02u block=%u log_all=%d\n",
		threshold / 100, threshold % 100,
		delta / 100, delta % 100, block_size, (int)log_all);
	return 0;

err:
	if (em_wq) {
		destroy_workqueue(em_wq);
		em_wq = NULL;
	}
	if (em_fifo_ready) {
		kfifo_free(&em_fifo);
		em_fifo_ready = false;
	}
	if (em_scratch) {
		free_percpu(em_scratch);
		em_scratch = NULL;
	}
	if (em_work_cache) {
		kmem_cache_destroy(em_work_cache);
		em_work_cache = NULL;
	}
	if (em_state_cache) {
		kmem_cache_destroy(em_state_cache);
		em_state_cache = NULL;
	}
	if (em_buckets) {
		kvfree(em_buckets);
		em_buckets = NULL;
	}
	return ret;
}

static void __exit em_exit(void)
{
	unregister_kprobe(&em_kprobe);

	atomic_set(&em_started, 0);
	em_shutdown = true;
	wake_up_interruptible_all(&em_wait);

	if (em_wq) {
		destroy_workqueue(em_wq);
		em_wq = NULL;
	}

	misc_deregister(&em_misc);

	if (em_fifo_ready) {
		kfifo_free(&em_fifo);
		em_fifo_ready = false;
	}

	if (em_scratch) {
		free_percpu(em_scratch);
		em_scratch = NULL;
	}

	em_free_states();
	kvfree(em_buckets);
	em_buckets = NULL;

	if (em_work_cache) {
		kmem_cache_destroy(em_work_cache);
		em_work_cache = NULL;
	}
	if (em_state_cache) {
		kmem_cache_destroy(em_state_cache);
		em_state_cache = NULL;
	}

	pr_info(EM_NAME ": выгружен\n");
}

module_init(em_init);
module_exit(em_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("BOS bonus_3");
MODULE_DESCRIPTION("Мониторинг записи и обнаружение шифрования по энтропии Шеннона");
MODULE_VERSION("1.0");
