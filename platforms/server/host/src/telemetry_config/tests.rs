use super::*;
use std::cell::Cell;

fn config(
    values: &[(&str, &str)],
    headers: Option<Result<&str, ()>>,
) -> Result<Option<Config>, Error> {
    Config::from_sources(
        "fixture-app",
        |key| {
            values
                .iter()
                .find(|(k, _)| *k == key)
                .map(|(_, v)| Ok((*v).into()))
        },
        || headers.map(|r| r.map(str::to_owned)),
    )
}

#[test]
fn absent_or_empty_endpoint_short_circuits_other_settings_and_secret_access() {
    for value in [None, Some(Ok(String::new()))] {
        let calls = Cell::new(0);
        let result = Config::from_sources(
            "unused",
            |name| {
                assert_eq!(name, ENDPOINT);
                calls.set(calls.get() + 1);
                value.clone()
            },
            || panic!("a disabled exporter cannot read authentication headers"),
        );
        assert!(result.unwrap().is_none());
        assert_eq!(calls.get(), 1);
    }
}

#[test]
fn defaults_and_explicit_modes_keep_secret_inputs_out_of_app_settings() {
    assert!(!SETTING_NAMES.contains(&HEADERS));
    let default = config(&[(ENDPOINT, "https://collector.test/base")], None)
        .unwrap()
        .unwrap();
    assert_eq!(default.service_name(), "fixture-app");
    assert_eq!(default.parent_mode(), ParentMode::Link);
    default.authorize(|url, headers, allow| {
        assert_eq!(url, "https://collector.test/base");
        assert_eq!(headers, "");
        assert!(!allow);
    });
    let configured = config(
        &[
            (ENDPOINT, "http://127.0.0.1:4318"),
            (SERVICE_NAME, "fixture-service"),
            (PARENT_MODE, "continue"),
            (ALLOW_PRIVATE, "true"),
        ],
        Some(Ok("Authorization=fixture-private-token")),
    )
    .unwrap()
    .unwrap();
    assert_eq!(configured.service_name(), "fixture-service");
    assert_eq!(configured.parent_mode(), ParentMode::Continue);
    configured.authorize(|url, headers, allow| {
        assert_eq!(url, "http://127.0.0.1:4318");
        assert_eq!(headers, "Authorization=fixture-private-token");
        assert!(allow);
    });
}

#[test]
fn invalid_inputs_fail_with_constant_categories_and_never_echo_values() {
    for (name, value, expected) in [
        (
            ENDPOINT,
            "https://user:fixture-private-token@collector.test",
            Error::Endpoint,
        ),
        (
            ENDPOINT,
            "https://collector.test/?token=fixture-private-token",
            Error::Endpoint,
        ),
        (
            ENDPOINT,
            "https://collector.test/\r\nheader",
            Error::Endpoint,
        ),
        (ENDPOINT, "ftp://collector.test", Error::Endpoint),
        (PARENT_MODE, "CONTINUE", Error::ParentMode),
        (PARENT_MODE, "fixture-private-token", Error::ParentMode),
        (ALLOW_PRIVATE, "1", Error::AllowPrivate),
        (ALLOW_PRIVATE, "TRUE", Error::AllowPrivate),
    ] {
        let mut values = vec![(ENDPOINT, "https://collector.test")];
        values.retain(|(k, _)| *k != name);
        values.push((name, value));
        let error = config(&values, None).err().unwrap();
        assert_eq!(error, expected);
        assert!(!error.to_string().contains("fixture-private-token"));
        assert!(!format!("{error:?}").contains("fixture-private-token"));
    }
    for (name, size, expected) in [
        (ENDPOINT, 2049, Error::Endpoint),
        (SERVICE_NAME, 257, Error::ServiceName),
    ] {
        let value = "x".repeat(size);
        let values = if name == ENDPOINT {
            vec![(name, value.as_str())]
        } else {
            vec![(ENDPOINT, "https://collector.test"), (name, value.as_str())]
        };
        assert_eq!(config(&values, None).err(), Some(expected));
    }
    for invalid in ["x=fixture-private-token\r\n", "x=ü", &"x".repeat(8193)] {
        assert_eq!(
            config(&[(ENDPOINT, "https://collector.test")], Some(Ok(invalid))).err(),
            Some(Error::Headers)
        );
    }
}

#[test]
fn non_utf8_sources_are_rejected_without_using_an_environment_fallback() {
    for (name, expected) in [
        (ENDPOINT, Error::Endpoint),
        (SERVICE_NAME, Error::ServiceName),
        (PARENT_MODE, Error::ParentMode),
        (ALLOW_PRIVATE, Error::AllowPrivate),
    ] {
        let result = Config::from_sources(
            "fixture",
            |key| {
                if key == name {
                    Some(Err(()))
                } else if key == ENDPOINT {
                    Some(Ok("https://collector.test".into()))
                } else {
                    None
                }
            },
            || None,
        );
        assert_eq!(result.err(), Some(expected));
    }
    assert_eq!(
        config(&[(ENDPOINT, "https://collector.test")], Some(Err(()))).err(),
        Some(Error::Headers)
    );
}
