//! `/test/noecho`: turn the terminal's echo and line editing off and end
//! without turning them back on, as a program that crashes in raw mode
//! does. The "shell" scenario runs it and then types a command: the shell
//! must have put its own settings back, so the command is echoed.
//! Exits with 0, or 1 if descriptor 0 is not a terminal.

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;

/// Program entry point.
pub fn main() noreturn {
    var t: abi.Termios = undefined;
    if (lib.tcgetattr(0, &t) != 0) lib.exit(1);
    t.lflag &= ~@as(u32, abi.TERMIOS.ECHO | abi.TERMIOS.ICANON);
    if (lib.tcsetattr(0, &t) != 0) lib.exit(1);
    lib.write("echo is off\n");
    lib.exit(0);
}
