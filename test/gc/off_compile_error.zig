//! Without `-fgc`, returning the address of a local is a compile error, as in the base language.
// gc-test: needs=nothing flags=none expect=compile-error:returning_address_of_expired_local_variable

noinline fn escape(value: u32) *u32 {
    var local = value;
    return &local;
}

pub fn main() void {
    _ = escape(1);
}
