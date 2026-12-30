//! 检出 / 更新的逐行输出解析与按动作计数。
//!
//! SVN 的 `checkout` / `update` 每处理一个路径输出一行，形如：
//!
//! ```text
//! A    co1/a.txt
//! UU   a.txt
//!  U   prop-only.txt
//! C    conflict.txt
//! ```
//!
//! 状态列固定占前两列（内容状态、属性状态），第三到第五列是空格，路径从第六列
//! （字节下标 5）开始。只把符合该布局的行识别为文件动作，其余输出（`Updating '.'`、
//! `Summary of conflicts`、`svn: E…` 等）原样保留为普通日志。

use std::sync::Arc;

/// 逐行日志回调：在 SVN 输出到达时同步调用，实现方应尽快返回。
pub type LineSink = Arc<dyn Fn(String) + Send + Sync>;

/// SVN 检出 / 更新输出中的动作字母。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum LogAction {
    Added,
    Deleted,
    Updated,
    Conflicted,
    Merged,
    Existed,
    Replaced,
    Blocked,
}

impl LogAction {
    pub const ALL: [LogAction; 8] = [
        LogAction::Added,
        LogAction::Deleted,
        LogAction::Updated,
        LogAction::Conflicted,
        LogAction::Merged,
        LogAction::Existed,
        LogAction::Replaced,
        LogAction::Blocked,
    ];

    /// 与 `svn status` 一致的动作字母。
    pub fn code(self) -> char {
        match self {
            LogAction::Added => 'A',
            LogAction::Deleted => 'D',
            LogAction::Updated => 'U',
            LogAction::Conflicted => 'C',
            LogAction::Merged => 'G',
            LogAction::Existed => 'E',
            LogAction::Replaced => 'R',
            LogAction::Blocked => 'B',
        }
    }

    pub fn from_code(code: char) -> Option<Self> {
        match code {
            'A' => Some(LogAction::Added),
            'D' => Some(LogAction::Deleted),
            'U' => Some(LogAction::Updated),
            'C' => Some(LogAction::Conflicted),
            'G' => Some(LogAction::Merged),
            'E' => Some(LogAction::Existed),
            'R' => Some(LogAction::Replaced),
            'B' => Some(LogAction::Blocked),
            _ => None,
        }
    }
}

/// 按动作累计的条数；日志超过保留上限被淘汰的条目仍计入。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ActionCounts {
    pub added: usize,
    pub deleted: usize,
    pub updated: usize,
    pub conflicted: usize,
    pub merged: usize,
    pub existed: usize,
    pub replaced: usize,
    pub blocked: usize,
}

impl ActionCounts {
    pub fn record(&mut self, action: LogAction) {
        match action {
            LogAction::Added => self.added += 1,
            LogAction::Deleted => self.deleted += 1,
            LogAction::Updated => self.updated += 1,
            LogAction::Conflicted => self.conflicted += 1,
            LogAction::Merged => self.merged += 1,
            LogAction::Existed => self.existed += 1,
            LogAction::Replaced => self.replaced += 1,
            LogAction::Blocked => self.blocked += 1,
        }
    }

    pub fn count(&self, action: LogAction) -> usize {
        match action {
            LogAction::Added => self.added,
            LogAction::Deleted => self.deleted,
            LogAction::Updated => self.updated,
            LogAction::Conflicted => self.conflicted,
            LogAction::Merged => self.merged,
            LogAction::Existed => self.existed,
            LogAction::Replaced => self.replaced,
            LogAction::Blocked => self.blocked,
        }
    }

    pub fn total(&self) -> usize {
        LogAction::ALL
            .iter()
            .map(|action| self.count(*action))
            .sum()
    }
}

/// 解析一行检出 / 更新输出；命中文件动作行时返回动作与路径。
pub fn parse_action_line(line: &str) -> Option<(LogAction, String)> {
    let bytes = line.as_bytes();
    if bytes.len() < 6 {
        return None;
    }
    // 前两列是内容 / 属性状态，随后三列固定为空格。
    if bytes[2] != b' ' || bytes[3] != b' ' || bytes[4] != b' ' {
        return None;
    }
    let content = LogAction::from_code(bytes[0] as char);
    let property = LogAction::from_code(bytes[1] as char);
    // 内容列有效时优先取内容列；仅属性变更的行首列为空格。
    let action = match (bytes[0] == b' ', content, property) {
        (false, Some(action), _) => action,
        (true, _, Some(action)) => action,
        _ => return None,
    };
    let path = line[5..].trim_end();
    if path.is_empty() {
        return None;
    }
    Some((action, path.to_string()))
}

#[cfg(test)]
mod tests {
    use super::{parse_action_line, ActionCounts, LogAction};

    #[test]
    fn action_lines_are_parsed_from_the_fixed_status_columns() {
        assert_eq!(
            parse_action_line("A    co1/a.txt"),
            Some((LogAction::Added, "co1/a.txt".into()))
        );
        assert_eq!(
            parse_action_line("D    b.txt"),
            Some((LogAction::Deleted, "b.txt".into()))
        );
        assert_eq!(
            parse_action_line("UU   a.txt"),
            Some((LogAction::Updated, "a.txt".into()))
        );
        assert_eq!(
            parse_action_line(" U   prop-only.txt"),
            Some((LogAction::Updated, "prop-only.txt".into()))
        );
        assert_eq!(
            parse_action_line("C    conflict.txt"),
            Some((LogAction::Conflicted, "conflict.txt".into()))
        );
        assert_eq!(
            parse_action_line("G    merged.txt"),
            Some((LogAction::Merged, "merged.txt".into()))
        );
        assert_eq!(
            parse_action_line("R    replaced.txt"),
            Some((LogAction::Replaced, "replaced.txt".into()))
        );
        assert_eq!(
            parse_action_line("B    blocked.txt"),
            Some((LogAction::Blocked, "blocked.txt".into()))
        );
        // 属性列优先于空的内容列；内容列存在时以内容列为准。
        assert_eq!(
            parse_action_line(" C   tree.txt"),
            Some((LogAction::Conflicted, "tree.txt".into()))
        );
    }

    #[test]
    fn plain_output_is_not_treated_as_file_actions() {
        assert_eq!(parse_action_line("Checked out revision 3."), None);
        assert_eq!(parse_action_line("Updated to revision 4."), None);
        assert_eq!(parse_action_line("At revision 4."), None);
        assert_eq!(parse_action_line("Updating '.':"), None);
        assert_eq!(parse_action_line("Restored 'a.txt'"), None);
        assert_eq!(parse_action_line("Summary of conflicts:"), None);
        assert_eq!(parse_action_line("  Text conflicts: 1"), None);
        assert_eq!(parse_action_line("svn: E155004: Working copy locked"), None);
        assert_eq!(parse_action_line("A   "), None);
        assert_eq!(parse_action_line(""), None);
    }

    #[test]
    fn counts_accumulate_per_action_and_keep_a_total() {
        let mut counts = ActionCounts::default();
        for line in ["A    a", "A    b", "U    c", "C    d", " U   e"] {
            let (action, _) = parse_action_line(line).unwrap();
            counts.record(action);
        }
        assert_eq!(counts.added, 2);
        assert_eq!(counts.updated, 2);
        assert_eq!(counts.conflicted, 1);
        assert_eq!(counts.deleted, 0);
        assert_eq!(counts.total(), 5);
    }
}
