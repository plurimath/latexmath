//! Latexmath Native Extension
//!
//! The MRI tier of latexmath: it compiles the engine's latexmath-rs crate
//! with its magnus bindings enabled.

use magnus::{Error, Ruby};

/// Initialize the Latexmath native extension
///
/// This sets up Latexmath::Native with the transport queries and the two
/// parse requests from latexmath-rs.
#[magnus::init]
fn init(ruby: &Ruby) -> Result<(), Error> {
    // The native surface is Ractor-callable: a parse is strings in, JSON
    // out, through the engine's own immutable artifact tables. No Ruby
    // object is retained across a call.
    unsafe { rb_sys::rb_ext_ractor_safe(true) };

    latexmath::ruby::init(ruby)
}
