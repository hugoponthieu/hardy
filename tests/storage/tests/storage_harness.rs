#[cfg(feature = "postgres")]
use core::num::NonZeroU32;

#[cfg(feature = "postgres")]
use hardy_postgres_storage::{Error as PostgresError, PostgresStorage};

use storage_tests::*;

storage_meta_tests!(memory, storage_tests::memory_meta_setup);
storage_meta_tests!(sqlite, storage_tests::sqlite_meta_setup);

storage_blob_tests!(memory_blob, storage_tests::memory_blob_setup);
storage_blob_tests!(localdisk, storage_tests::localdisk_blob_setup);

storage_recovery_tests!(sqlite_recovery, storage_tests::sqlite_meta_setup);

// Needs `--features postgres` and a running PostgreSQL (`postgres_meta_setup`).
#[cfg(feature = "postgres")]
storage_meta_tests!(postgres, async storage_tests::postgres_meta_setup);

#[cfg(feature = "postgres")]
storage_recovery_tests!(postgres_recovery, async storage_tests::postgres_meta_setup);

#[cfg(feature = "postgres")]
mod postgres_migrations {
    use super::{NonZeroU32, PostgresError, PostgresStorage};

    #[tokio::test]
    async fn fresh_database_requires_schema_upgrade() {
        let (_guard, database_url) = storage_tests::postgres_database_setup().await;
        let result = PostgresStorage::builder()
            .database_url(database_url)
            .max_connections(NonZeroU32::MIN)
            .min_connections(0)
            .build(false)
            .await;

        assert!(matches!(result, Err(PostgresError::UpgradeRequired(1))));
    }
}

// Needs `--features s3` and a running S3 or MinIO (`s3_blob_setup`).
#[cfg(feature = "s3")]
storage_blob_tests!(s3, async storage_tests::s3_blob_setup);
