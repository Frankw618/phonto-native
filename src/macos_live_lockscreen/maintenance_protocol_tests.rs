use super::protocol::validate_wire_value;
use serde_json::{Value, json};

const REPORTS: &[&str] = &[
    include_str!("../../tests/fixtures/protocol/cleanup-planned.json"),
    include_str!("../../tests/fixtures/protocol/cleanup-cleaned.json"),
    include_str!("../../tests/fixtures/protocol/cleanup-partial.json"),
    include_str!("../../tests/fixtures/protocol/cleanup-orphans.json"),
    include_str!("../../tests/fixtures/protocol/uninstall-planned.json"),
    include_str!("../../tests/fixtures/protocol/uninstall-complete.json"),
    include_str!("../../tests/fixtures/protocol/finalize-uninstall-planned.json"),
    include_str!("../../tests/fixtures/protocol/finalize-uninstall-complete.json"),
];

#[test]
fn maintenance_protocol_preserves_complete_preview_and_result_contract() {
    for fixture in REPORTS {
        let value: Value = serde_json::from_str(fixture).unwrap();
        validate_wire_value(&value).unwrap();
        for field in [
            "plan_token",
            "managed_count",
            "managed_bytes",
            "backup_bytes",
            "legacy_bytes",
            "reclaimable_bytes",
            "retained_bytes",
            "items",
            "blockers",
            "cleanup_pending",
        ] {
            let mut incomplete = value.clone();
            incomplete["report"].as_object_mut().unwrap().remove(field);
            assert!(
                validate_wire_value(&incomplete).is_err(),
                "accepted omitted {field}"
            );
        }
    }
    for fixture in [
        include_str!("../../tests/fixtures/protocol/remove-cleanup-pending.json"),
        include_str!("../../tests/fixtures/protocol/restore-cleaned.json"),
        include_str!("../../tests/fixtures/protocol/list-maintenance.json"),
    ] {
        validate_wire_value(&serde_json::from_str(fixture).unwrap()).unwrap();
    }
}

#[test]
fn maintenance_protocol_rejects_misleading_sizes_statuses_and_pending_flags() {
    let base: Value = serde_json::from_str(REPORTS[0]).unwrap();
    for (field, invalid) in [
        ("plan_token", json!("")),
        ("managed_count", json!(-1)),
        ("managed_bytes", json!(1.5)),
        ("retained_bytes", json!("0")),
        ("cleanup_pending", json!("false")),
        ("blockers", json!([null])),
        ("items", json!([{}])),
    ] {
        let mut value = base.clone();
        value["report"][field] = invalid;
        assert!(
            validate_wire_value(&value).is_err(),
            "accepted invalid {field}"
        );
    }
    let mut wrong_status = base;
    wrong_status["status"] = json!("uninstalled");
    assert!(validate_wire_value(&wrong_status).is_err());
    let mut missing_pending: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/remove-cleanup-pending.json"
    ))
    .unwrap();
    missing_pending["cleanup"]
        .as_object_mut()
        .unwrap()
        .remove("pending");
    assert!(validate_wire_value(&missing_pending).is_err());
}
