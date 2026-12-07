// Reading styles derived from src/lib/messageThemes.ts; reader controls stay Cupertino.
// shortcut: mail-action toolbar layouts await scoped mail services.
//
// Model notes (from the old theme definitions):
// - `paper`/`ink` are the mail-body sheet colors. Themes whose old body uses
//   a light sheet keep a white sheet in dark mode too (console always;
//   wechat/telegram/imessage in dark mode) — sender-authored HTML assumes a
//   light background there.
// - Adaptive themes (card, mailbox) render the body on the surface itself,
//   so they carry `darkPaper`/`darkInk` for the dark surface values.
// - `fontSize`/`titleSize` are the old per-theme body and subject sizes.
enum MessageReadingTheme {
  card(
    'Card',
    '卡片',
    lightPage: '#f2f2f4',
    darkPage: '#1c1c1e',
    darkPaper: '#1a1a1a',
    ink: '#1a1a1a',
    darkInk: '#e0e0e0',
    link: '#d4714e',
    width: null,
    fontSize: 14,
    titleSize: 19,
  ),
  mailbox(
    'Mailbox',
    '收件箱',
    lightPage: '#ffffff',
    darkPage: '#1a1a1a',
    paper: '#ffffff',
    darkPaper: '#1a1a1a',
    ink: '#1a1a1a',
    darkInk: '#e0e0e0',
    link: '#d4714e',
    width: null,
    padding: 0,
    radius: 0,
    leading: 1.55,
    fontSize: 13.5,
    titleSize: 15,
  ),
  letter(
    'Letter',
    '信笺',
    lightPage: '#f4efe6',
    darkPage: '#1b1815',
    paper: '#fffdf8',
    ink: '#3b3229',
    link: '#a2603a',
    font: 'Georgia, "Times New Roman", serif',
    width: 640,
    padding: 28,
    radius: 3,
    leading: 1.85,
    fontSize: 15,
    titleSize: 22,
  ),
  console(
    'Console',
    '控制台',
    lightPage: '#0f1115',
    darkPage: '#0f1115',
    ink: '#202124',
    link: '#5aa9ff',
    width: 860,
    leading: 1.7,
    fontSize: 14,
    titleSize: 17,
  ),
  claude(
    'Claude',
    'Claude',
    lightPage: '#f6f3ec',
    darkPage: '#1f1e1c',
    paper: '#fffdfa',
    ink: '#33312b',
    link: '#bc5f3e',
    headingFont: 'Georgia, "Times New Roman", serif',
    width: 700,
    padding: 30,
    radius: 14,
    leading: 1.72,
    fontSize: 15,
    titleSize: 22,
  ),
  wechat(
    'WeChat',
    '微信',
    lightPage: '#ededed',
    darkPage: '#111111',
    ink: '#191919',
    link: '#576b95',
    font: '"PingFang SC", "Microsoft YaHei", sans-serif',
    width: 860,
    padding: 16,
    radius: 4,
    leading: 1.78,
    fontSize: 16.5,
    titleSize: 17.5,
  ),
  telegram(
    'Telegram',
    'Telegram',
    lightPage: '#f4f4f5',
    darkPage: '#0e1621',
    ink: '#212121',
    link: '#3390ec',
    width: 860,
    leading: 1.6,
    fontSize: 14.5,
    titleSize: 16,
  ),
  imessage(
    'iMessage',
    'iMessage',
    lightPage: '#f2f2f7',
    darkPage: '#000000',
    link: '#007aff',
    width: 860,
    radius: 18,
    leading: 1.6,
    fontSize: 15,
    titleSize: 17,
  );

  const MessageReadingTheme(
    this.english,
    this.chinese, {
    this.lightPage = '#ffffff',
    required this.darkPage,
    this.paper = '#ffffff',
    this.darkPaper,
    this.ink = '#1c1c1e',
    this.darkInk,
    this.link = '#ac4828',
    this.font = '-apple-system, BlinkMacSystemFont, sans-serif',
    this.headingFont,
    this.width = 760,
    this.padding = 20,
    this.radius = 12,
    this.leading = 1.65,
    required this.fontSize,
    required this.titleSize,
  });

  final String english;
  final String chinese;
  final String lightPage;
  final String darkPage;
  // Keep sender-authored dark text readable, including when the app is dark.
  final String paper;
  final String? darkPaper;
  final String ink;
  final String? darkInk;
  final String link;
  final String font;
  final String? headingFont;
  final int? width;
  final int padding;
  final int radius;
  final double leading;
  final double fontSize;
  final double titleSize;

  String label(bool useChinese) => useChinese ? chinese : english;
}
