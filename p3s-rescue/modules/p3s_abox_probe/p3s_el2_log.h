/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Shared HARX EL2 log page parser and bounded no-progress state machine
 * for p3s_abox_probe (#60). Compiled directly in both the kernel module and
 * host-only unit tests to keep parsing and stop rules identical.
 */

#ifndef P3S_EL2_LOG_H
#define P3S_EL2_LOG_H

#ifdef __KERNEL__
#include <linux/kernel.h>
#include <linux/string.h>
#include <linux/types.h>
#else
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
typedef unsigned long long u64;
#endif

#define EXYNOS_EL2_LOG_SINGLE_MAX_LINES		24U
#define EXYNOS_EL2_LOG_FULL_MAX_PAGES		64U
#define EXYNOS_EL2_LOG_FULL_MAX_LINES		4096U
#define EXYNOS_EL2_LOG_DMESG_BUDGET_DEFAULT	(64U * 1024U)
#define EXYNOS_EL2_LOG_LINE_BUF_LEN		128U
#define EXYNOS_EL2_LOG_DMESG_OVERHEAD		56U
#define EXYNOS_EL2_LOG_SELF_NOTICE_LIMIT	2U

typedef int (*p3s_el2_read_page_fn)(void *ctx, unsigned int page_idx,
				    void *buf, size_t page_size,
				    unsigned long *a0_out);
typedef void (*p3s_el2_emit_line_fn)(void *ctx, unsigned int line_idx,
				     const char *line);

struct p3s_el2_log_opts {
	bool full_mode;
	unsigned int max_pages;
	unsigned int max_lines;
	size_t max_dmesg_bytes;
	size_t page_size;
};

struct p3s_el2_log_result {
	unsigned int pages_read;
	unsigned int hvc_calls;
	unsigned int lines_emitted;
	unsigned int meaningful_lines;
	unsigned int self_notice_lines;
	unsigned int consecutive_self_notice_pages;
	size_t bytes_copied;
	size_t dmesg_bytes_emitted;
	unsigned long last_a0;
	bool page_truncated;
	bool complete;
	const char *stop_reason;
};

static inline bool p3s_el2_is_space(char c)
{
	return c == ' ' || c == '\t' || c == '\r';
}

static inline bool p3s_el2_is_digit(char c)
{
	return c >= '0' && c <= '9';
}

static inline bool p3s_el2_is_upper(char c)
{
	return c >= 'A' && c <= 'Z';
}

static inline const char *p3s_el2_strip_ts_prefix(const char *s)
{
	const char *p = s;
	bool saw_digit = false;
	size_t span = 0;

	while (p3s_el2_is_space(*p))
		p++;

	if (*p != '[')
		return p;

	p++;
	while (*p && *p != ']' && span < 36) {
		if (p3s_el2_is_digit(*p))
			saw_digit = true;
		else if (!p3s_el2_is_space(*p) && *p != '.' && *p != ':')
			return s;
		p++;
		span++;
	}

	if (*p != ']' || !saw_digit)
		return s;

	p++;
	while (p3s_el2_is_space(*p))
		p++;

	return p;
}

static inline bool p3s_el2_line_is_self_notice(const char *line)
{
	const char *p = p3s_el2_strip_ts_prefix(line);
	const char *q = p;
	size_t len;
	static const char n1[] = "exynos_set_el2_log: exynos_get_el2_log called";
	static const char n2[] = "exynos_get_el2_log called";

	/* Skip optional severity tag like "NOTICE:" followed by spaces */
	while (p3s_el2_is_upper(*q))
		q++;
	if (q > p && *q == ':') {
		q++;
		while (p3s_el2_is_space(*q))
			q++;
		p = q;
	}

	len = strlen(p);
	while (len > 0 && p3s_el2_is_space(p[len - 1]))
		len--;

	if (len == sizeof(n1) - 1 && strncmp(p, n1, len) == 0)
		return true;
	if (len == sizeof(n2) - 1 && strncmp(p, n2, len) == 0)
		return true;

	return false;
}

static inline u64 p3s_el2_fnv1a_step(u64 h, const char *s)
{
	while (*s) {
		h ^= (unsigned char)*s++;
		h *= 1099511628211ULL;
	}
	h ^= (unsigned char)'\n';
	h *= 1099511628211ULL;
	return h;
}

static inline bool p3s_el2_next_sanitized_line(const char *buf, size_t limit,
					       size_t *pos, char *out,
					       size_t out_sz)
{
	while (*pos < limit && buf[*pos]) {
		size_t n = 0;

		while (*pos < limit && buf[*pos] && buf[*pos] != '\n') {
			unsigned char c = (unsigned char)buf[(*pos)++];

			if (n + 1 < out_sz && c >= 0x20 && c < 0x7f)
				out[n++] = (char)c;
		}
		if (*pos < limit && buf[*pos] == '\n')
			(*pos)++;

		while (n > 0 && p3s_el2_is_space(out[n - 1]))
			n--;
		out[n] = '\0';
		if (n > 0)
			return true;
	}

	return false;
}

static inline void p3s_el2_scan_page(const char *buf, size_t limit,
				     unsigned int *meaningful_out,
				     unsigned int *self_notice_out,
				     u64 *meaningful_hash_out)
{
	size_t pos = 0;
	char line[EXYNOS_EL2_LOG_LINE_BUF_LEN];
	unsigned int meaningful = 0;
	unsigned int self_notice = 0;
	u64 hash = 14695981039346656037ULL;

	while (p3s_el2_next_sanitized_line(buf, limit, &pos, line,
					   sizeof(line))) {
		if (p3s_el2_line_is_self_notice(line)) {
			self_notice++;
		} else {
			meaningful++;
			hash = p3s_el2_fnv1a_step(hash, p3s_el2_strip_ts_prefix(line));
		}
	}

	*meaningful_out = meaningful;
	*self_notice_out = self_notice;
	*meaningful_hash_out = hash;
}

static inline void p3s_el2_emit_page(const char *buf, size_t limit,
				     const struct p3s_el2_log_opts *opts,
				     p3s_el2_emit_line_fn emit_fn, void *ctx,
				     struct p3s_el2_log_result *res,
				     bool *hit_line_cap,
				     bool *hit_dmesg_cap,
				     bool *has_more_lines)
{
	size_t pos = 0;
	char line[EXYNOS_EL2_LOG_LINE_BUF_LEN];

	*hit_line_cap = false;
	*hit_dmesg_cap = false;
	*has_more_lines = false;

	while (p3s_el2_next_sanitized_line(buf, limit, &pos, line,
					   sizeof(line))) {
		size_t line_cost = strlen(line) + EXYNOS_EL2_LOG_DMESG_OVERHEAD;

		if (res->lines_emitted >= opts->max_lines) {
			*hit_line_cap = true;
			*has_more_lines = true;
			return;
		}
		if (opts->max_dmesg_bytes > 0 &&
		    res->dmesg_bytes_emitted + line_cost > opts->max_dmesg_bytes) {
			*hit_dmesg_cap = true;
			*has_more_lines = true;
			return;
		}

		emit_fn(ctx, res->lines_emitted, line);
		res->lines_emitted++;
		res->dmesg_bytes_emitted += line_cost;
	}
}

static inline void p3s_el2_collect_logs(const struct p3s_el2_log_opts *opts,
					p3s_el2_read_page_fn read_fn,
					p3s_el2_emit_line_fn emit_fn,
					void *ctx, char *cur_buf,
					char *prev_buf,
					struct p3s_el2_log_result *res)
{
	unsigned int page_idx = 0;
	bool has_prev_raw = false;
	bool has_prev_meaningful = false;
	u64 prev_meaningful_hash = 0;
	unsigned int prev_meaningful_cnt = 0;
	size_t limit;

	memset(res, 0, sizeof(*res));
	res->complete = false;
	res->stop_reason = "incomplete_unstarted";

	if (!cur_buf || opts->page_size < 2 || opts->max_pages == 0) {
		res->stop_reason = "incomplete_invalid_args";
		return;
	}

	limit = opts->page_size - 1;

	while (page_idx < opts->max_pages) {
		unsigned long a0 = 0;
		unsigned int page_meaningful = 0;
		unsigned int page_self_notice = 0;
		u64 page_meaningful_hash = 0;
		bool hit_line_cap = false;
		bool hit_dmesg_cap = false;
		bool has_more = false;
		int rc;

		memset(cur_buf, 0, opts->page_size);
		rc = read_fn(ctx, page_idx, cur_buf, opts->page_size, &a0);
		res->hvc_calls++;
		res->last_a0 = a0;
		cur_buf[limit] = '\0';

		if (rc != 0 || a0 != 0) {
			res->stop_reason = "incomplete_hvc_error";
			return;
		}

		p3s_el2_scan_page(cur_buf, limit, &page_meaningful,
				  &page_self_notice, &page_meaningful_hash);

		if (page_meaningful == 0 && page_self_notice == 0) {
			res->stop_reason = "incomplete_empty_page";
			return;
		}

		if (has_prev_raw &&
		    memcmp(cur_buf, prev_buf, opts->page_size) == 0) {
			res->stop_reason = "incomplete_identical_page";
			return;
		}

		if (opts->full_mode) {
			if (page_meaningful == 0 && page_self_notice > 0) {
				res->consecutive_self_notice_pages++;
				if (res->consecutive_self_notice_pages >=
				    EXYNOS_EL2_LOG_SELF_NOTICE_LIMIT) {
					res->stop_reason =
						"incomplete_self_notice_loop";
					return;
				}
			} else {
				res->consecutive_self_notice_pages = 0;
				if (has_prev_meaningful &&
				    page_meaningful == prev_meaningful_cnt &&
				    page_meaningful_hash == prev_meaningful_hash) {
					res->stop_reason =
						"incomplete_no_progress";
					return;
				}
				prev_meaningful_hash = page_meaningful_hash;
				prev_meaningful_cnt = page_meaningful;
				has_prev_meaningful = true;
			}
		}

		if (prev_buf) {
			memcpy(prev_buf, cur_buf, opts->page_size);
			has_prev_raw = true;
		}

		res->pages_read++;
		res->bytes_copied += opts->page_size;
		res->meaningful_lines += page_meaningful;
		res->self_notice_lines += page_self_notice;

		p3s_el2_emit_page(cur_buf, limit, opts, emit_fn, ctx, res,
				  &hit_line_cap, &hit_dmesg_cap, &has_more);
		page_idx++;

		if (hit_dmesg_cap) {
			res->page_truncated = true;
			res->stop_reason = "incomplete_dmesg_budget_cap";
			return;
		}
		if (hit_line_cap) {
			res->page_truncated = has_more;
			res->stop_reason = opts->full_mode ?
				"incomplete_line_cap" :
				"incomplete_single_page_line_cap";
			return;
		}
		if (page_idx >= opts->max_pages) {
			res->stop_reason = opts->full_mode ?
				"incomplete_byte_cap" :
				"incomplete_single_page_limit";
			return;
		}
	}
}

#endif /* P3S_EL2_LOG_H */
