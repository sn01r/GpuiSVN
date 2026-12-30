//! 检出 / 更新通知日志的状态模型（与界面解耦，便于单测）。
//!
//! 每条输出行记录到达时的耗时偏移、原始文本以及解析出的动作与路径；
//! 按动作计数独立于条目缓冲，超出 [`TASK_LOG_LIMIT`] 被淘汰的旧条目仍计入统计。

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use svn_core::svn::{parse_action_line, ActionCounts, LogAction};

use crate::app::TaskKind;
use crate::i18n::Lang;

/// 通知列表保留的最大条目数；更早的条目滚动淘汰，只保留计数。
pub const TASK_LOG_LIMIT: usize = 2000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TaskStage {
    Running,
    Completed,
    Failed,
    Cancelled,
}

impl TaskStage {
    pub fn label(self, lang: Lang) -> &'static str {
        match self {
            TaskStage::Running => lang.pick("进行中", "Running"),
            TaskStage::Completed => lang.pick("完成", "Completed"),
            TaskStage::Failed => lang.pick("失败", "Failed"),
            TaskStage::Cancelled => lang.pick("已取消", "Cancelled"),
        }
    }
}

#[derive(Clone, Debug)]
pub struct TaskLogEntry {
    /// 全局递增序号（从 1 开始），即使旧条目被淘汰也不会复用。
    #[allow(dead_code)]
    pub seq: u64,
    /// 到达时距任务开始的耗时。
    pub elapsed: Duration,
    pub text: String,
    pub action: Option<LogAction>,
    pub path: Option<String>,
}

#[derive(Clone, Debug)]
pub struct TaskLog {
    pub kind: TaskKind,
    pub stage: TaskStage,
    pub started: Instant,
    pub finished: Option<Instant>,
    pub entries: VecDeque<TaskLogEntry>,
    /// 按动作累计，含已被淘汰的条目。
    pub counts: ActionCounts,
    /// 收到过的输出行总数。
    pub total_lines: u64,
    /// 因超过上限被淘汰的条目数。
    pub dropped_entries: u64,
    /// 用户向上滚动后暂停自动跟随；「Jump to latest」清除。
    pub paused: bool,
}

impl TaskLog {
    pub fn new(kind: TaskKind) -> Self {
        Self {
            kind,
            stage: TaskStage::Running,
            started: Instant::now(),
            finished: None,
            entries: VecDeque::new(),
            counts: ActionCounts::default(),
            total_lines: 0,
            dropped_entries: 0,
            paused: false,
        }
    }

    /// 追加一行输出；返回追加后的条目数。任务结束后到达的迟到行仍会记录，
    /// 但不改变已冻结的阶段与耗时（调用方用代次防止旧任务的行混入新日志）。
    pub fn push(&mut self, line: String, now: Instant) -> usize {
        let elapsed = now.saturating_duration_since(self.started);
        let parsed = parse_action_line(&line);
        let (action, path) = match parsed {
            Some((action, path)) => (Some(action), Some(path)),
            None => (None, None),
        };
        if let Some(action) = action {
            self.counts.record(action);
        }
        self.total_lines += 1;
        let seq = self.total_lines;
        self.entries.push_back(TaskLogEntry {
            seq,
            elapsed,
            text: line,
            action,
            path,
        });
        while self.entries.len() > TASK_LOG_LIMIT {
            self.entries.pop_front();
            self.dropped_entries += 1;
        }
        self.entries.len()
    }

    pub fn finish(&mut self, stage: TaskStage, now: Instant) {
        if self.finished.is_some() {
            return;
        }
        self.stage = stage;
        self.finished = Some(now);
    }

    /// 已运行耗时；结束后固定为总耗时。
    pub fn elapsed(&self, now: Instant) -> Duration {
        match self.finished {
            Some(finished) => finished.saturating_duration_since(self.started),
            None => now.saturating_duration_since(self.started),
        }
    }
}

/// 紧凑耗时：`0.4s`、`12.3s`、`1m 05s`。
pub fn format_elapsed(elapsed: Duration) -> String {
    let millis = elapsed.as_millis();
    if millis < 10_000 {
        return format!("{:.1}s", elapsed.as_secs_f64());
    }
    let secs = elapsed.as_secs();
    if secs < 60 {
        return format!("{secs}s");
    }
    format!("{}m {:02}s", secs / 60, secs % 60)
}

#[cfg(test)]
mod tests {
    use super::{format_elapsed, TaskLog, TaskStage, TASK_LOG_LIMIT};
    use crate::app::TaskKind;
    use std::time::{Duration, Instant};

    #[test]
    fn entries_are_capped_but_counts_survive_eviction() {
        let mut log = TaskLog::new(TaskKind::Update);
        let base = log.started;
        for index in 0..(TASK_LOG_LIMIT + 50) {
            let line = if index % 2 == 0 {
                format!("A    file-{index}.txt")
            } else {
                format!("U    file-{index}.txt")
            };
            log.push(line, base + Duration::from_millis(index as u64));
        }
        assert_eq!(log.entries.len(), TASK_LOG_LIMIT);
        assert_eq!(log.total_lines, (TASK_LOG_LIMIT + 50) as u64);
        assert_eq!(log.dropped_entries, 50);
        // 最新条目保留在尾部，且序号连续增长。
        let last = log.entries.back().unwrap();
        assert_eq!(last.seq, (TASK_LOG_LIMIT + 50) as u64);
        // 前 50 条已被淘汰，但按动作计数仍包含全部行。
        assert_eq!(log.counts.added + log.counts.updated, TASK_LOG_LIMIT + 50);
        assert_eq!(log.counts.added, (TASK_LOG_LIMIT + 50) / 2);
        assert_eq!(log.entries.front().unwrap().seq, 51);
    }

    #[test]
    fn stage_sticks_after_finish_and_late_lines_are_still_recorded() {
        let mut log = TaskLog::new(TaskKind::Checkout);
        let now = Instant::now();
        log.push("A    a.txt".into(), now);
        log.finish(TaskStage::Cancelled, now);
        log.push("A    late.txt".into(), now);
        assert_eq!(log.stage, TaskStage::Cancelled);
        assert_eq!(log.finished, Some(now));
        assert_eq!(log.total_lines, 2);
        assert_eq!(log.counts.added, 2);
    }

    #[test]
    fn elapsed_formats_compactly() {
        assert_eq!(format_elapsed(Duration::from_millis(400)), "0.4s");
        assert_eq!(format_elapsed(Duration::from_millis(12_300)), "12s");
        assert_eq!(format_elapsed(Duration::from_millis(65_000)), "1m 05s");
    }
}
