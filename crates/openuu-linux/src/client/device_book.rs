use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::models::{app_config_dir, format_target_for_display, SavedDevice};

pub struct DeviceBookStore {
    path: PathBuf,
    devices: Mutex<Vec<SavedDevice>>,
}

impl DeviceBookStore {
    pub fn load() -> Self {
        Self::load_from(app_config_dir().join("device_book.json"))
    }

    pub fn load_from(path: PathBuf) -> Self {
        let list: Vec<SavedDevice> = std::fs::read_to_string(&path)
            .ok()
            .and_then(|raw| serde_json::from_str(&raw).ok())
            .unwrap_or_default();
        Self {
            path,
            devices: Mutex::new(list),
        }
    }

    pub fn list(&self) -> Vec<SavedDevice> {
        self.devices
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub fn upsert(&self, target: &str, alias: &str, pin: &str, endpoint_id: &str, os: &str) {
        let clean_target = target.trim();
        if clean_target.is_empty() {
            return;
        }
        let now_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);

        if let Ok(mut list) = self.devices.lock() {
            if let Some(existing) = list
                .iter_mut()
                .find(|d| d.target.eq_ignore_ascii_case(clean_target))
            {
                if !alias.trim().is_empty() {
                    existing.alias = alias.trim().to_string();
                }
                if !pin.trim().is_empty() {
                    existing.pin = pin.trim().to_string();
                }
                if !endpoint_id.trim().is_empty() {
                    existing.endpoint_id = endpoint_id.trim().to_string();
                }
                if !os.trim().is_empty() {
                    existing.os = os.trim().to_string();
                }
                existing.last_connected_ms = now_ms;
            } else {
                list.insert(
                    0,
                    SavedDevice {
                        id: uuid::Uuid::new_v4().to_string(),
                        alias: if alias.trim().is_empty() {
                            format_target_for_display(clean_target)
                        } else {
                            alias.trim().to_string()
                        },
                        target: clean_target.to_string(),
                        pin: pin.trim().to_string(),
                        endpoint_id: endpoint_id.trim().to_string(),
                        os: os.trim().to_string(),
                        last_connected_ms: now_ms,
                        allow_inbound: false,
                    },
                );
            }
            self.persist_locked(&list);
        }
    }

    pub fn remove(&self, id: &str) {
        if let Ok(mut list) = self.devices.lock() {
            list.retain(|d| d.id != id);
            self.persist_locked(&list);
        }
    }

    fn persist_locked(&self, list: &[SavedDevice]) {
        if let Ok(json) = serde_json::to_string_pretty(list) {
            let _ = std::fs::write(&self.path, json);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn upsert_keeps_full_ticket_target_and_uses_compact_default_alias() {
        let path = std::env::temp_dir().join(format!(
            "openuu-device-book-test-{}.json",
            uuid::Uuid::new_v4()
        ));
        let store = DeviceBookStore::load_from(path.clone());
        let long_ticket = format!("openuu://{}", "x".repeat(740));

        store.upsert(&long_ticket, "", "123456", "", "");
        let list = store.list();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].target, long_ticket);
        assert!(list[0].alias.chars().count() < 40);
        assert!(list[0].alias.starts_with("openuu://"));

        let _ = std::fs::remove_file(path);
    }
}
