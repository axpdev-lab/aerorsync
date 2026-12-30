//! Compiles the code in the repository README as a documentation test, so the
//! example a reader copies cannot fall behind the crate.

#[cfg(doctest)]
#[doc = include_str!("../../README.md")]
pub struct Readme;
