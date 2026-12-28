//! 更新后的本地 BASE 对比：从工作副本的 pristine 存储读出更新前后的两份基准
//! 文件，在本地生成与 `svn diff` 相同形态的统一差异。
//!
//! 任何一环不满足（缺校验和、pristine 不在、二进制/图片、体量过大）都返回
//! `None`，由调用方回退到仓库端的 `svn diff`。

use std::path::{Path, PathBuf};

/// 走本地对比的单侧文件上限：超过后交回 `svn diff`，避免在 UI 刷新时
/// 搬运过大的文件。
const MAX_LOCAL_FILE_BYTES: u64 = 4 * 1024 * 1024;

/// 行数乘积上限：LCS 动态规划的表大小上限，超出则回退。
const MAX_LCS_CELLS: usize = 2_000_000;

/// 统一差异的上下文行数。
const CONTEXT_LINES: usize = 3;

/// 校验和必须是 40 位十六进制（SHA-1），否则拒绝拼路径。
fn is_valid_checksum(checksum: &str) -> bool {
    checksum.len() == 40 && checksum.bytes().all(|byte| byte.is_ascii_hexdigit())
}

/// 定位工作副本里某份 pristine 文件的路径。
///
/// SVN 1.8+ 的存储布局是 `.svn/pristine/<前两位>/<完整校验和>.svn-base`。
pub(super) fn pristine_path(workspace: &str, checksum: &str) -> Option<PathBuf> {
    if !is_valid_checksum(checksum) {
        return None;
    }
    let checksum = checksum.to_ascii_lowercase();
    Some(
        Path::new(workspace)
            .join(".svn/pristine")
            .join(&checksum[..2])
            .join(format!("{checksum}.svn-base")),
    )
}

/// 读取一份 pristine 的原始字节；不存在或超出体量上限时返回 `None`。
pub(super) fn read_pristine(workspace: &str, checksum: &str) -> Option<Vec<u8>> {
    let path = pristine_path(workspace, checksum)?;
    let metadata = std::fs::metadata(&path).ok()?;
    if !metadata.is_file() || metadata.len() > MAX_LOCAL_FILE_BYTES {
        return None;
    }
    std::fs::read(path).ok()
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Op {
    Equal,
    Delete,
    Insert,
}

fn split_lines(text: &str) -> (Vec<&str>, bool) {
    if text.is_empty() {
        return (Vec::new(), true);
    }
    // 统一按 `\n` 切分，保留每行是否以换行结尾的信息。
    let has_trailing_newline = text.ends_with('\n');
    let mut lines: Vec<&str> = text.split('\n').collect();
    if has_trailing_newline {
        lines.pop();
    }
    let lines = lines
        .into_iter()
        .map(|line| line.strip_suffix('\r').unwrap_or(line))
        .collect();
    (lines, has_trailing_newline)
}

/// 用 LCS 动态规划求编辑脚本；规模超出上限时返回 `None`。
fn edit_script(old: &[&str], new: &[&str]) -> Option<Vec<Op>> {
    let (n, m) = (old.len(), new.len());
    let cells = (n + 1).checked_mul(m + 1)?;
    if cells > MAX_LCS_CELLS {
        return None;
    }
    let mut table = vec![0u32; cells];
    let width = m + 1;
    for i in (0..n).rev() {
        for j in (0..m).rev() {
            table[i * width + j] = if old[i] == new[j] {
                table[(i + 1) * width + j + 1] + 1
            } else {
                table[(i + 1) * width + j].max(table[i * width + j + 1])
            };
        }
    }
    let mut ops = Vec::with_capacity(n + m);
    let (mut i, mut j) = (0, 0);
    while i < n && j < m {
        if old[i] == new[j] {
            ops.push(Op::Equal);
            i += 1;
            j += 1;
        } else if table[(i + 1) * width + j] >= table[i * width + j + 1] {
            ops.push(Op::Delete);
            i += 1;
        } else {
            ops.push(Op::Insert);
            j += 1;
        }
    }
    while i < n {
        ops.push(Op::Delete);
        i += 1;
    }
    while j < m {
        ops.push(Op::Insert);
        j += 1;
    }
    Some(ops)
}

/// 计算每一行的旧/新行号与所属 hunk。返回 (old_before, new_before, content_ops)：
/// `old_before`/`new_before` 是该行之前已经消耗的旧/新行数。
struct Line<'a> {
    op: Op,
    text: &'a str,
    old_before: usize,
    new_before: usize,
}

fn annotate<'a>(old: &[&'a str], new: &[&'a str], ops: &[Op]) -> Vec<Line<'a>> {
    let mut lines = Vec::with_capacity(ops.len());
    let (mut old_used, mut new_used) = (0usize, 0usize);
    for &op in ops {
        let text = match op {
            Op::Equal => {
                let text = old[old_used];
                old_used += 1;
                new_used += 1;
                text
            }
            Op::Delete => {
                let text = old[old_used];
                old_used += 1;
                text
            }
            Op::Insert => {
                let text = new[new_used];
                new_used += 1;
                text
            }
        };
        // 记录该行之前的消耗量：hunk 起点由此推导。
        let old_before = match op {
            Op::Equal | Op::Delete => old_used - 1,
            Op::Insert => old_used,
        };
        let new_before = match op {
            Op::Equal | Op::Insert => new_used - 1,
            Op::Delete => new_used,
        };
        lines.push(Line {
            op,
            text,
            old_before,
            new_before,
        });
    }
    lines
}

fn hunk_ranges(lines: &[Line<'_>]) -> Vec<(usize, usize)> {
    let changed: Vec<usize> = lines
        .iter()
        .enumerate()
        .filter(|(_, line)| line.op != Op::Equal)
        .map(|(index, _)| index)
        .collect();
    if changed.is_empty() {
        return Vec::new();
    }
    let mut ranges: Vec<(usize, usize)> = Vec::new();
    let (mut start, mut end) = (
        changed[0].saturating_sub(CONTEXT_LINES),
        (changed[0] + CONTEXT_LINES + 1).min(lines.len()),
    );
    for &index in &changed[1..] {
        let next_start = index.saturating_sub(CONTEXT_LINES);
        let next_end = (index + CONTEXT_LINES + 1).min(lines.len());
        if next_start <= end {
            end = next_end;
        } else {
            ranges.push((start, end));
            start = next_start;
            end = next_end;
        }
    }
    ranges.push((start, end));
    // 相邻 hunk 在上下文重叠时合并；这里再检查一次尾部的连续性。
    ranges
}

fn push_no_newline_marker(output: &mut String) {
    output.push_str("\\ No newline at end of file\n");
}

/// 生成统一差异文本，格式与 `svn diff` 的输出对齐（`Index:`、`===`、`---`/`+++`、
/// `@@` hunk）。内容无差异或规模过大时返回 `None`。
pub(super) fn unified_diff(
    path: &str,
    old_rev: u64,
    new_rev: u64,
    old_text: &str,
    new_text: &str,
) -> Option<String> {
    if old_text == new_text {
        return None;
    }
    let (old_lines, old_newline) = split_lines(old_text);
    let (new_lines, new_newline) = split_lines(new_text);
    let ops = edit_script(&old_lines, &new_lines)?;
    let lines = annotate(&old_lines, &new_lines, &ops);
    let ranges = hunk_ranges(&lines);
    if ranges.is_empty() {
        return None;
    }
    let mut output = String::new();
    output.push_str(&format!("Index: {path}\n"));
    output.push_str("===================================================================\n");
    output.push_str(&format!("--- {path}\t(revision {old_rev})\n"));
    output.push_str(&format!("+++ {path}\t(revision {new_rev})\n"));
    for (start, end) in ranges {
        let slice = &lines[start..end];
        let (mut old_count, mut new_count) = (0usize, 0usize);
        for line in slice {
            match line.op {
                Op::Equal => {
                    old_count += 1;
                    new_count += 1;
                }
                Op::Delete => old_count += 1,
                Op::Insert => new_count += 1,
            }
        }
        let first = &slice[0];
        let old_start = if old_count == 0 {
            first.old_before
        } else {
            first.old_before + 1
        };
        let new_start = if new_count == 0 {
            first.new_before
        } else {
            first.new_before + 1
        };
        output.push_str(&format!(
            "@@ -{old_start},{old_count} +{new_start},{new_count} @@\n"
        ));
        for line in slice {
            let prefix = match line.op {
                Op::Equal => ' ',
                Op::Delete => '-',
                Op::Insert => '+',
            };
            output.push(prefix);
            output.push_str(line.text);
            output.push('\n');
            let missing_newline = match line.op {
                Op::Insert => !new_newline && line.new_before + 1 == new_lines.len(),
                Op::Delete => !old_newline && line.old_before + 1 == old_lines.len(),
                Op::Equal => {
                    let at_old_end = line.old_before + 1 == old_lines.len() && !old_newline;
                    let at_new_end = line.new_before + 1 == new_lines.len() && !new_newline;
                    at_old_end || at_new_end
                }
            };
            if missing_newline {
                push_no_newline_marker(&mut output);
            }
        }
    }
    Some(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_path_traversal_and_short_checksums() {
        assert!(pristine_path("/wc", "../../etc/passwd").is_none());
        assert!(pristine_path("/wc", "abc").is_none());
        assert!(pristine_path("/wc", &"g".repeat(40)).is_none());
        let path = pristine_path("/wc", "7BBEF45B3BC70855010E02460717643125C3BECA").unwrap();
        assert_eq!(
            path,
            Path::new("/wc/.svn/pristine/7b/7bbef45b3bc70855010e02460717643125c3beca.svn-base")
        );
    }

    #[test]
    fn renders_unified_hunks_like_svn_diff() {
        let old = "keep\nold\ntail\n";
        let new = "keep\nnew\nadded\ntail\n";
        let diff = unified_diff("src/a.txt", 2, 3, old, new).unwrap();
        assert_eq!(
            diff,
            "Index: src/a.txt\n\
             ===================================================================\n\
             --- src/a.txt\t(revision 2)\n\
             +++ src/a.txt\t(revision 3)\n\
             @@ -1,3 +1,4 @@\n\
             \x20keep\n\
             -old\n\
             +new\n\
             +added\n\
             \x20tail\n"
        );
    }

    #[test]
    fn separates_distant_changes_and_marks_missing_newline() {
        let old: String = (1..=20).map(|n| format!("line{n}\n")).collect();
        let mut new = old
            .replace("line2\n", "line2 changed\n")
            .replace("line19\n", "line19 changed\n");
        // 去掉末尾换行，旧侧有换行、新侧没有，触发 no-newline 标记。
        new.pop();
        let diff = unified_diff("a.txt", 1, 2, &old, &new).unwrap();
        assert!(diff.contains("@@ -1,5 +1,5 @@"), "{diff}");
        assert!(diff.contains("@@ -16,5 +16,5 @@"), "{diff}");
        assert!(diff.ends_with("\\ No newline at end of file\n"), "{diff}");
    }

    #[test]
    fn skips_identical_or_oversized_inputs() {
        assert!(unified_diff("a", 1, 2, "same\n", "same\n").is_none());
        let huge: String = "x\n".repeat(1500);
        let huge_new = format!("{huge}y\n");
        assert!(unified_diff("a", 1, 2, &huge, &huge_new).is_none());
    }

    #[test]
    fn handles_empty_sides() {
        let added = unified_diff("a", 1, 2, "", "one\ntwo\n").unwrap();
        assert!(added.contains("@@ -0,0 +1,2 @@"), "{added}");
        let removed = unified_diff("a", 2, 3, "one\ntwo\n", "").unwrap();
        assert!(removed.contains("@@ -1,2 +0,0 @@"), "{removed}");
    }
}
