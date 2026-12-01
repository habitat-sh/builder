//! Configuration and live SeaweedFS compatibility checks for the existing S3 client.
use super::*;

fn handler(backend: S3Backend, endpoint: String) -> S3Handler {
    S3Handler::new(S3Cfg { backend,
                           endpoint,
                           key_id: "test-key".into(),
                           secret_key: "test-secret".into(),
                           bucket_name: "artifacts".into() })
}

struct UploadFile(PathBuf);
impl UploadFile {
    fn new(size: usize) -> Self {
        let path = std::env::temp_dir().join(format!("builder-s3-{}", uuid::Uuid::new_v4()));
        std::fs::write(&path, vec![b'Z'; size]).unwrap();
        Self(path)
    }
}
impl Drop for UploadFile {
    fn drop(&mut self) { let _ = std::fs::remove_file(&self.0); }
}

#[test]
fn existing_s3_configuration_supports_custom_endpoints_without_changing_artifactory() {
    use crate::{bldr_core::config::ConfigFile,
                config::Config};
    for (name, endpoint, backend) in [("aws", "eu-west-1", S3Backend::Aws),
                                      ("seaweedfs", "http://127.0.0.1:19090", S3Backend::Seaweedfs),
                                      ("minio", "http://127.0.0.1:9000", S3Backend::Seaweedfs)]
    {
        let config = Config::from_raw(&format!(
            r#"
            [s3]
            backend = "{}"
            endpoint = "{}"
            key_id = "builder"
            secret_key = "test-secret"
            bucket_name = "artifacts"
            [artifactory]
            api_url = "http://artifactory:8080"
            api_key = "existing-key"
            repo = "existing-repo"
        "#,
            name, endpoint
        )).unwrap();
        assert_eq!(config.s3.backend, backend);
        assert_eq!(config.s3.endpoint, endpoint);
        assert_eq!(config.s3.key_id, "builder");
        assert_eq!(config.s3.secret_key, "test-secret");
        assert_eq!(config.s3.bucket_name, "artifacts");
        assert_eq!(config.artifactory.api_url, "http://artifactory:8080");
        assert_eq!(config.artifactory.api_key, "existing-key");
        assert_eq!(config.artifactory.repo, "existing-repo");
    }
    assert_eq!(Config::from_raw("").unwrap().s3.backend,
               S3Backend::Seaweedfs);
}

#[test]
fn aws_signing_region_is_unchanged_and_seaweedfs_uses_us_east_1() {
    for (backend, endpoint, expected_region) in
        [(S3Backend::Aws, "eu-west-1", "eu-west-1"),
         (S3Backend::Seaweedfs, "http://127.0.0.1:9000", "us-east-1")]
    {
        let handler = handler(backend, endpoint.into());
        assert_eq!(handler.client.config().region().unwrap().as_ref(),
                   expected_region);
    }
}

#[tokio::test]
#[ignore = "requires a running SeaweedFS endpoint and explicit test credentials"]
async fn live_seaweedfs_roundtrip_and_delete_for_single_and_multipart_uploads() {
    use futures::StreamExt;
    let endpoint = std::env::var("BUILDER_TEST_S3_ENDPOINT").expect("test endpoint");
    let bucket = format!("builder-sdk-{}", uuid::Uuid::new_v4());
    let handler =
        S3Handler::new(S3Cfg { backend: S3Backend::Seaweedfs,
                               endpoint,
                               key_id:
                                   std::env::var("BUILDER_TEST_S3_KEY_ID").expect("test access key"),
                               secret_key:
                                   std::env::var("BUILDER_TEST_S3_SECRET_KEY").expect("test secret"),
                               bucket_name: bucket.clone() });
    handler.client
           .create_bucket()
           .bucket(&bucket)
           .send()
           .await
           .unwrap();
    for size in [1024, 2 * MINLIMIT + 1] {
        let file = UploadFile::new(size);
        let ident = format!("storage-test/roundtrip/{}/20200101000000", size).parse()
                                                                             .unwrap();
        let target = "x86_64-linux".parse().unwrap();
        handler.upload(&file.0, &ident, target).await.unwrap();
        assert_eq!(handler.size_of(&ident, target).await.unwrap(), size as i64);
        let metadata = handler.client
                              .head_object()
                              .bucket(&bucket)
                              .key(s3_key(&ident, target).unwrap())
                              .send()
                              .await
                              .unwrap();
        if size >= MINLIMIT {
            // The test object spans three parts in the existing uploader.
            assert!(metadata.e_tag().unwrap().ends_with("-3\""));
        }
        let (_, mut stream) = handler.download_stream(&ident, target).await.unwrap();
        let mut bytes = Vec::new();
        while let Some(chunk) = stream.next().await {
            bytes.extend_from_slice(&chunk.unwrap());
        }
        assert_eq!(bytes, std::fs::read(&file.0).unwrap());
        handler.delete(&ident, target).await.unwrap();
        let error = handler.client
                           .head_object()
                           .bucket(&bucket)
                           .key(s3_key(&ident, target).unwrap())
                           .send()
                           .await
                           .unwrap_err();
        assert!(error.as_service_error().unwrap().is_not_found());
    }
    let pending = handler.client
                         .list_multipart_uploads()
                         .bucket(&bucket)
                         .send()
                         .await
                         .unwrap();
    assert!(pending.uploads().is_empty());
    handler.client
           .delete_bucket()
           .bucket(bucket)
           .send()
           .await
           .unwrap();
}
