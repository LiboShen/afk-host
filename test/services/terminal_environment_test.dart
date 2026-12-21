/// Checks the PTY environment: host basics kept, AFK identity applied, and
/// the terminal the host app was started from never leaking through.
library;

import 'package:afk_host/services/terminal_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('PTYs identify as AFK, not as the launching terminal', () {
    final env = TerminalSession.shellEnvironment({
      'PATH': '/usr/bin',
      'HOME': '/home/test',
      'LANG': 'en_US.UTF-8',
      'TERM': 'screen-256color',
      'TERM_PROGRAM': 'tmux',
      'TERM_PROGRAM_VERSION': '3.4',
      'COLORTERM': '',
      'TMUX': '/tmp/tmux-501/default,1,0',
      'GHOSTTY_RESOURCES_DIR': '/Applications/Ghostty.app/Contents/Resources',
      'SECRET_TOKEN': 'x',
    }, '1.7.1');
    expect(env['PATH'], '/usr/bin');
    expect(env['HOME'], '/home/test');
    expect(env['LANG'], 'en_US.UTF-8');
    expect(env['TERM'], 'xterm-256color');
    expect(env['TERM_PROGRAM'], 'AFK');
    expect(env['TERM_PROGRAM_VERSION'], '1.7.1');
    expect(env['COLORTERM'], 'truecolor');
    expect(env['TMUX'], '');
    expect(env['GHOSTTY_RESOURCES_DIR'], '');
    expect(env.containsKey('SECRET_TOKEN'), isFalse);
  });
}
