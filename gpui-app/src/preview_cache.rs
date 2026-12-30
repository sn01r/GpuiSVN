//! 更新页差异的 LRU 缓存：同一工作区、同一路径与修订对的差异只算一次，
//! 近期看过的固定版本差异可直接复用。

use std::collections::{HashMap, VecDeque};

use svn_core::svn::FilePreviewResult;

/// 缓存键：工作区 + 路径 + 旧/新修订。
#[derive(Clone, PartialEq, Eq, Hash, Debug)]
pub struct DiffCacheKey {
    pub workspace: String,
    pub path: String,
    pub old_rev: u64,
    pub new_rev: u64,
}

impl DiffCacheKey {
    pub fn new(workspace: &str, path: &str, old_rev: Option<u64>, new_rev: Option<u64>) -> Self {
        Self {
            workspace: workspace.to_string(),
            path: path.to_string(),
            old_rev: old_rev.unwrap_or(0),
            new_rev: new_rev.unwrap_or(0),
        }
    }
}

/// 固定容量的 LRU 缓存；`order` 前端是最久未使用的键，后端是最近使用的键。
pub struct PreviewCache {
    capacity: usize,
    order: VecDeque<DiffCacheKey>,
    entries: HashMap<DiffCacheKey, FilePreviewResult>,
}

impl PreviewCache {
    pub fn new(capacity: usize) -> Self {
        Self {
            capacity,
            order: VecDeque::new(),
            entries: HashMap::new(),
        }
    }

    pub fn contains(&self, key: &DiffCacheKey) -> bool {
        self.entries.contains_key(key)
    }

    /// 命中时把键移到最近使用端并返回结果副本。
    pub fn get(&mut self, key: &DiffCacheKey) -> Option<FilePreviewResult> {
        let value = self.entries.get(key)?.clone();
        self.touch(key);
        Some(value)
    }

    /// 写入结果；满员时淘汰最久未使用的一项。
    pub fn insert(&mut self, key: DiffCacheKey, value: FilePreviewResult) {
        if self.capacity == 0 {
            return;
        }
        if self.entries.contains_key(&key) {
            self.touch(&key);
        } else {
            while self.entries.len() >= self.capacity {
                let Some(oldest) = self.order.pop_front() else {
                    break;
                };
                self.entries.remove(&oldest);
            }
            self.order.push_back(key.clone());
        }
        self.entries.insert(key, value);
    }

    #[allow(dead_code)]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    fn touch(&mut self, key: &DiffCacheKey) {
        if let Some(index) = self.order.iter().position(|entry| entry == key) {
            self.order.remove(index);
        }
        self.order.push_back(key.clone());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use svn_core::svn::DiffDisplay;

    fn preview(marker: &str) -> FilePreviewResult {
        FilePreviewResult {
            result: DiffDisplay {
                path: marker.to_string(),
                diff: marker.to_string(),
                line_offsets: vec![0],
                old_revision: 1,
                new_revision: 2,
                truncated: false,
            },
            preview_kind: "text",
            image_data: None,
            can_open: false,
        }
    }

    fn key(path: &str) -> DiffCacheKey {
        DiffCacheKey::new("/wc", path, Some(1), Some(2))
    }

    #[test]
    fn reuses_recent_results_and_evicts_the_least_recent() {
        let mut cache = PreviewCache::new(2);
        cache.insert(key("a.txt"), preview("a"));
        cache.insert(key("b.txt"), preview("b"));
        assert_eq!(cache.len(), 2);
        // 命中 a 后它成为最近使用，再插入 c 时淘汰 b。
        assert!(cache.get(&key("a.txt")).is_some());
        cache.insert(key("c.txt"), preview("c"));
        assert_eq!(cache.len(), 2);
        assert!(!cache.contains(&key("b.txt")));
        assert!(cache.get(&key("a.txt")).is_some());
        assert!(cache.get(&key("c.txt")).is_some());
    }

    #[test]
    fn keys_distinguish_revisions_and_zero_capacity_never_stores() {
        let mut cache = PreviewCache::new(2);
        cache.insert(
            DiffCacheKey::new("/wc", "a.txt", Some(1), Some(2)),
            preview("12"),
        );
        cache.insert(
            DiffCacheKey::new("/wc", "a.txt", Some(2), Some(3)),
            preview("23"),
        );
        assert_eq!(
            cache
                .get(&DiffCacheKey::new("/wc", "a.txt", Some(1), Some(2)))
                .unwrap()
                .result
                .diff,
            "12"
        );
        let mut empty = PreviewCache::new(0);
        empty.insert(key("a.txt"), preview("a"));
        assert_eq!(empty.len(), 0);
    }
}
