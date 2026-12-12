# Foreground commands stream when stdout is a terminal. Tests assert on
# captured stdout, including when the runner itself is attached to a tty.
System.put_env("ALCHEMSH_CAPTURE", "1")
ExUnit.start()
