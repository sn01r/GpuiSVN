//! 检出 / 更新通知日志面板：阶段、耗时、按动作计数与可滚动条目列表。

use gpui_kit::component::scroll::{Scrollbar, ScrollbarAxis};
use gpui_kit::component::{button::Button, IconName, Sizable as _};
use gpui_kit::component::{h_flex, v_flex};
use gpui_kit::*;

use crate::app::{AppView, TaskKind};
use crate::i18n::Lang;
use crate::task_log::{format_elapsed, TaskLogEntry, TaskStage};
use crate::ui::Palette;

/// 日志列表每行固定高度；虚拟列表按首行高度铺其余行。
pub const LOG_ROW_HEIGHT: f32 = 20.;

/// 与 `svn status` 一致的动作含义文案。
fn action_label(action: svn_core::svn::LogAction, lang: Lang) -> &'static str {
    use svn_core::svn::LogAction;
    match action {
        LogAction::Added => lang.pick("新增", "Added"),
        LogAction::Deleted => lang.pick("删除", "Deleted"),
        LogAction::Updated => lang.pick("更新", "Updated"),
        LogAction::Conflicted => lang.pick("冲突", "Conflicted"),
        LogAction::Merged => lang.pick("合并", "Merged"),
        LogAction::Existed => lang.pick("已存在", "Existed"),
        LogAction::Replaced => lang.pick("替换", "Replaced"),
        LogAction::Blocked => lang.pick("阻塞", "Blocked"),
    }
}

fn action_color(action: svn_core::svn::LogAction, p: &Palette) -> gpui::Rgba {
    use svn_core::svn::LogAction;
    match action {
        LogAction::Added | LogAction::Merged => p.success,
        LogAction::Conflicted | LogAction::Blocked => p.error,
        LogAction::Deleted => p.warning,
        _ => p.primary,
    }
}

/// 面板整体：标题行（任务、阶段、耗时、计数、Jump to latest）+ 动作统计 + 列表。
pub fn render(this: &mut AppView, cx: &mut Context<AppView>, p: &Palette) -> AnyElement {
    let lang = this.lang();
    let now = std::time::Instant::now();
    let Some(log) = this.task_log.as_ref() else {
        return div().into_any_element();
    };
    let title = match log.kind {
        TaskKind::Checkout => lang.pick("检出日志", "Checkout log"),
        TaskKind::Update => lang.pick("更新日志", "Update log"),
        _ => lang.pick("任务日志", "Task log"),
    };
    let stage_color = match log.stage {
        TaskStage::Running => p.primary,
        TaskStage::Completed => p.success,
        TaskStage::Failed => p.error,
        TaskStage::Cancelled => p.warning,
    };
    let elapsed = log.elapsed(now);
    let total_lines = log.total_lines;
    let kept = log.entries.len();
    let paused = log.paused;
    let counts = log.counts;
    let stage = log.stage;

    let mut header = h_flex()
        .items_center()
        .gap_2()
        .px_3()
        .py_2()
        .flex_none()
        .border_b_1()
        .border_color(p.outline_variant)
        .child(
            div()
                .text_sm()
                .font_weight(FontWeight::SEMIBOLD)
                .child(title),
        )
        .child(
            h_flex()
                .items_center()
                .gap_1()
                .px(px(6.))
                .py(px(1.))
                .rounded(px(4.))
                .bg(p.surface_container)
                .text_xs()
                .text_color(stage_color)
                .child(stage.label(lang)),
        )
        .child(
            div()
                .text_xs()
                .font_family("Menlo")
                .text_color(p.muted)
                .child(SharedString::from(format_elapsed(elapsed))),
        )
        .child(div().flex_1());
    if paused {
        header = header.child(
            Button::new("task-log-latest")
                .outline()
                .xsmall()
                .icon(IconName::ArrowDown)
                .label(lang.pick("跳到最新", "Jump to latest"))
                .on_click(cx.listener(|this, _, _, cx| this.jump_task_log_to_latest(cx))),
        );
    }

    // 按动作统计：只列出出现过的动作，总计始终可见。
    let mut summary = h_flex()
        .items_center()
        .gap_2()
        .px_3()
        .py_1()
        .flex_none()
        .flex_wrap()
        .border_b_1()
        .border_color(p.outline_variant)
        .text_xs()
        .text_color(p.muted);
    if counts.total() == 0 {
        summary = summary.child(lang.pick("暂无文件动作", "No file actions yet"));
    } else {
        for action in svn_core::svn::LogAction::ALL {
            let count = counts.count(action);
            if count == 0 {
                continue;
            }
            summary = summary.child(
                h_flex()
                    .items_center()
                    .gap_1()
                    .child(
                        div()
                            .font_family("Menlo")
                            .font_weight(FontWeight::BOLD)
                            .text_color(action_color(action, p))
                            .child(SharedString::from(action.code().to_string())),
                    )
                    .child(SharedString::from(format!(
                        "{} {count}",
                        action_label(action, lang)
                    ))),
            );
        }
    }
    // 条目超过保留上限时说明截断，计数仍覆盖全部输出。
    if total_lines as usize > kept {
        summary = summary.child(SharedString::from(format!(
            "{} {} / {}",
            lang.pick("显示最近", "showing latest"),
            kept,
            total_lines
        )));
    }

    let body: AnyElement = if kept == 0 {
        h_flex()
            .size_full()
            .items_center()
            .justify_center()
            .text_xs()
            .text_color(p.muted)
            .child(match stage {
                TaskStage::Running => lang.pick("等待 SVN 输出…", "Waiting for SVN output…"),
                _ => lang.pick("没有输出", "No output"),
            })
            .into_any_element()
    } else {
        let scroll = this.task_log_scroll.clone();
        let palette = *p;
        let list = uniform_list(
            "task-log-list",
            kept,
            cx.processor(
                move |this: &mut AppView,
                      range: std::ops::Range<usize>,
                      _window: &mut Window,
                      _cx: &mut Context<AppView>| {
                    let Some(log) = this.task_log.as_ref() else {
                        return Vec::new();
                    };
                    range
                        .filter_map(|index| {
                            log.entries
                                .get(index)
                                .map(|entry| log_row(entry, &palette, lang))
                        })
                        .collect()
                },
            ),
        );
        div()
            .relative()
            .flex_1()
            .min_h(px(0.))
            .overflow_hidden()
            .child(
                list.flex_grow_1()
                    .size_full()
                    .with_sizing_behavior(ListSizingBehavior::Auto)
                    .track_scroll(&scroll),
            )
            .child(
                div().absolute().inset_0().child(
                    Scrollbar::new(&scroll)
                        .axis(ScrollbarAxis::Vertical)
                        .viewport_from_layout(),
                ),
            )
            .into_any_element()
    };

    v_flex()
        .size_full()
        .min_h(px(0.))
        .bg(p.surface_lowest)
        .child(header)
        .child(summary)
        .child(body)
        .into_any_element()
}

fn log_row(entry: &TaskLogEntry, p: &Palette, lang: Lang) -> AnyElement {
    let mut row = h_flex()
        .h(px(LOG_ROW_HEIGHT))
        .flex_none()
        .items_center()
        .gap_2()
        .px_3()
        .overflow_hidden()
        .child(
            div()
                .w(px(52.))
                .flex_none()
                .text_xs()
                .font_family("Menlo")
                .text_color(p.muted)
                .child(SharedString::from(format!(
                    "+{}",
                    format_elapsed(entry.elapsed)
                ))),
        );
    match entry.action {
        Some(action) => {
            let path = entry.path.clone().unwrap_or_else(|| entry.text.clone());
            row = row
                .child(
                    div()
                        .w(px(14.))
                        .flex_none()
                        .text_xs()
                        .font_family("Menlo")
                        .font_weight(FontWeight::BOLD)
                        .text_color(action_color(action, p))
                        .child(SharedString::from(action.code().to_string())),
                )
                .child(
                    div()
                        .flex_1()
                        .min_w(px(0.))
                        .overflow_hidden()
                        .text_xs()
                        .font_family("Menlo")
                        .text_color(p.on_surface)
                        .child(SharedString::from(path)),
                )
                .child(
                    div()
                        .flex_none()
                        .text_xs()
                        .text_color(p.muted)
                        .child(action_label(action, lang)),
                );
        }
        None => {
            row = row.child(
                div()
                    .flex_1()
                    .min_w(px(0.))
                    .overflow_hidden()
                    .text_xs()
                    .font_family("Menlo")
                    .text_color(p.on_surface_variant)
                    .child(SharedString::from(entry.text.clone())),
            );
        }
    }
    row.into_any_element()
}
