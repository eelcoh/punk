use ambit_caps::{Entry, Kv, KvError};

/// This host does not give the app a key-value store.
pub(crate) struct NoKv;

impl Kv for NoKv {
    fn get(&self, _: &[u8]) -> Result<Option<Vec<u8>>, KvError> {
        Err(no_kv())
    }

    fn put(&self, _: &[u8], _: &[u8]) -> Result<(), KvError> {
        Err(no_kv())
    }

    fn delete(&self, _: &[u8]) -> Result<(), KvError> {
        Err(no_kv())
    }

    fn scan(&self, _: &[u8]) -> Result<Vec<Entry>, KvError> {
        Err(no_kv())
    }
}

fn no_kv() -> KvError {
    KvError::new("this app has no key-value store")
}
