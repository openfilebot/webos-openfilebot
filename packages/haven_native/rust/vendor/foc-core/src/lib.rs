pub mod abi;
pub mod car;
pub mod cose;
pub mod cbor;
pub mod dag_pb;
pub mod eip55;
pub mod fbl;
pub mod http_validation;
pub mod piece_cid;

pub use eip55::to_checksum_address;
pub use piece_cid::{ParsedPieceCidV2, PieceCidError, PieceTreeHasher};

/// Shared error taxonomy mirroring docs/01-architecture.md §6.
#[derive(Debug, thiserror::Error)]
pub enum FocError {
    #[error("malformed piece CID: {0}")]
    MalformedPieceCid(String),
    #[error("unsupported commitment: {0}")]
    UnsupportedCommitment(String),
    #[error("integrity mismatch: {0}")]
    IntegrityMismatch(String),
    #[error("invalid CAR: {0}")]
    InvalidCar(String),
    #[error("invalid FBL: {0}")]
    InvalidFbl(String),
}
