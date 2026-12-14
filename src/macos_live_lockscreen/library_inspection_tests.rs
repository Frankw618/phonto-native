use super::*;
use std::os::unix::fs::symlink;

fn fixture(count: usize) -> (tempfile::TempDir, Paths, Value, Vec<String>) {
    let temp = tempfile::tempdir().unwrap();
    let paths = Paths::new(temp.path().to_path_buf());
    fs::create_dir_all(&paths.videos).unwrap();
    fs::create_dir_all(&paths.thumbnails).unwrap();
    let ids: Vec<_> = (1..=count)
        .map(|i| Uuid::from_u128(i as u128).to_string().to_uppercase())
        .collect();
    let assets: Vec<_> = ids.iter().map(|id| {
        let resources = paths.resources(id);
        fs::write(&resources[0], "video").unwrap();
        fs::write(&resources[1], "thumbnail").unwrap();
        json!({"id":id,"categories":[CATEGORY],"subcategories":[SUBCATEGORY],
            "url-4K-SDR-240FPS":file_url(&resources[0]),"previewImage":file_url(&resources[1]),"localizedNameKey":"name"})
    }).collect();
    let mut catalog = json!({"assets":assets,"categories":[]});
    repair_category(&mut catalog).unwrap();
    (temp, paths, catalog, ids)
}

fn equivalent(catalog: &Value, paths: &Paths, ids: &[String]) {
    validate_catalog(catalog).unwrap();
    let index = LibraryResourceChecks::new(catalog, paths);
    for id in ids {
        assert_eq!(
            index.ensure_unshared(id).is_ok(),
            ensure_resources_unshared(catalog, std::slice::from_ref(id), paths).is_ok(),
            "target={id}, catalog={catalog}"
        );
    }
}

#[test]
fn indexed_read_preserves_shared_unknown_and_repaired_references() {
    let (_temp, paths, base, ids) = fixture(4);
    equivalent(&base, &paths, &ids);
    assert!(LibraryResourceChecks::new(&base, &paths).unshared.is_some());
    for text in [
        ids[0].clone(),
        format!("prefix-{}-suffix", ids[0].to_lowercase()),
        file_url(&paths.resources(&ids[0])[0]),
        paths.resources(&ids[0])[1].display().to_string(),
    ] {
        for location in 0..4 {
            let mut catalog = base.clone();
            match location {
                0 => catalog["extra"] = json!({"nested":[text]}),
                1 => catalog["assets"][1]["extra"] = json!({text.clone(): true}),
                2 => catalog["categories"][0]["extra"] = json!([text]),
                _ => catalog["categories"][0]["subcategories"][0]["extra"] = json!([text]),
            }
            equivalent(&catalog, &paths, &ids);
        }
    }
    // Known fields are overwritten by category repair, unknown ones survive.
    let mut catalog = base.clone();
    catalog["categories"][0]["localizedDescriptionKey"] = json!(ids[2]);
    catalog["categories"][0]["subcategories"][0]["preferredOrder"] = json!(ids[1]);
    equivalent(&catalog, &paths, &ids);
    catalog["assets"][1]["categories"] = json!([CATEGORY, "foreign"]);
    equivalent(&catalog, &paths, &ids);
}

#[test]
fn indexed_read_preserves_file_aliases_and_rare_category_failures() {
    let (temp, paths, base, ids) = fixture(3);
    let alias = temp.path().join("shared-video");
    symlink(paths.resources(&ids[1])[0].clone(), &alias).unwrap();
    let mut catalog = base.clone();
    catalog["unknown"] = json!(format!("file://localhost{}", alias.display()));
    equivalent(&catalog, &paths, &ids);
    for case in 0..5 {
        let mut catalog = base.clone();
        match case {
            0 => catalog["assets"][0]["previewImage"] = json!(""),
            1 => catalog["assets"][1]["previewImage"] = json!(""),
            2 => catalog["categories"][0]["localizedNameKey"] = json!("Foreign"),
            3 => catalog["categories"][0]["subcategories"] = json!({}),
            _ => catalog["categories"][0]["subcategories"]
                .as_array_mut()
                .unwrap()
                .push(json!({"id":SUBCATEGORY})),
        }
        equivalent(&catalog, &paths, &ids);
    }
    let (_temp, paths, mut catalog, ids) = fixture(1);
    equivalent(&catalog, &paths, &ids);
    catalog["external"] = json!(SUBCATEGORY);
    equivalent(&catalog, &paths, &ids);
}

#[test]
fn indexed_read_matches_original_checks_across_multiple_assets() {
    let (_temp, paths, catalog, ids) = fixture(12);
    let index = LibraryResourceChecks::new(&catalog, &paths);
    assert_eq!(index.unshared.as_ref().unwrap().len(), ids.len());
    for id in &ids {
        index.ensure_unshared(id).unwrap();
        ensure_resources_unshared(&catalog, std::slice::from_ref(id), &paths).unwrap();
    }
}

#[test]
#[ignore = "manual synthetic catalog performance comparison"]
fn catalog_reference_performance_comparison() {
    for count in [40, 200, 500] {
        let (_temp, paths, catalog, ids) = fixture(count);
        let start = std::time::Instant::now();
        for id in &ids {
            ensure_resources_unshared(&catalog, std::slice::from_ref(id), &paths).unwrap();
        }
        let original = start.elapsed();
        let start = std::time::Instant::now();
        let index = LibraryResourceChecks::new(&catalog, &paths);
        for id in &ids {
            index.ensure_unshared(id).unwrap();
        }
        eprintln!(
            "catalog reference checks: assets={count}, original_ms={:.3}, indexed_ms={:.3}",
            original.as_secs_f64() * 1000.0,
            start.elapsed().as_secs_f64() * 1000.0
        );
    }
}
