interface ShortcutItem {
  label: string;
  code: string;
  modifiers: string[];
  accent?: boolean;
}

const QUICK_CMD_SHORTCUTS: ShortcutItem[] = [
  { label: '⌘Space', code: 'space', modifiers: ['cmd'] },
  { label: '⌘K', code: 'k', modifiers: ['cmd'], accent: true },
  { label: '⌘L', code: 'l', modifiers: ['cmd'], accent: true },
  { label: '⌘C', code: 'c', modifiers: ['cmd'] },
  { label: '⌘V', code: 'v', modifiers: ['cmd'] },
  { label: '⌘Z', code: 'z', modifiers: ['cmd'] },
  { label: '⌘S', code: 's', modifiers: ['cmd'] },
  { label: '⌘A', code: 'a', modifiers: ['cmd'] }
];

const ZOOM_SHORTCUTS: ShortcutItem[] = [
  { label: '⌘-', code: '-', modifiers: ['cmd'] },
  { label: '⌘0', code: '0', modifiers: ['cmd'] },
  { label: '⌘+', code: '=', modifiers: ['cmd'] }
];

const FUNCTION_KEYS: ShortcutItem[] = [
  { label: 'F13', code: 'f13', modifiers: [] },
  { label: 'F14', code: 'f14', modifiers: [] },
  { label: 'F15', code: 'f15', modifiers: [] },
  { label: 'Fn', code: 'fn', modifiers: [] }
];

@Component
export struct FloatingKeys {
  @Prop panelWidth: number;
  @Require sendKey: (code: string, modifiers: string[]) => void = () => {};
  @Require rightClick: () => void = () => {};

  @Builder
  ShortcutButton(item: ShortcutItem) {
    Button(item.label)
      .height(38)
      .fontSize(14)
      .fontWeight(item.accent ? FontWeight.Medium : FontWeight.Normal)
      .backgroundColor(item.accent ? '#1D4ED8' : '#1E293B')
      .fontColor('#F8FAFC')
      .border({ width: 1, color: item.accent ? '#3B82F6' : '#334155' })
      .borderRadius(10)
      .padding({ left: 10, right: 10 })
      .onClick(() => this.sendKey(item.code, item.modifiers))
  }

  build() {
    Column({ space: 8 }) {
      // Row 1: Mac Cmd Shortcuts
      Scroll() {
        Row({ space: 6 }) {
          ForEach(QUICK_CMD_SHORTCUTS, (item: ShortcutItem) => {
            this.ShortcutButton(item)
          }, (item: ShortcutItem) => item.label)
        }
        .alignItems(VerticalAlign.Center)
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .height(38)

      // Row 2: Zoom Shortcuts + Function Keys
      Scroll() {
        Row({ space: 6 }) {
          ForEach(ZOOM_SHORTCUTS, (item: ShortcutItem) => {
            this.ShortcutButton(item)
          }, (item: ShortcutItem) => item.label)

          Divider()
            .vertical(true)
            .height(22)
            .color('#334155')

          ForEach(FUNCTION_KEYS, (item: ShortcutItem) => {
            this.ShortcutButton(item)
          }, (item: ShortcutItem) => item.label)
        }
        .alignItems(VerticalAlign.Center)
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .height(38)

      // Row 3: Touch-Emergency Keys + Nav Arrows
      Scroll() {
        Row({ space: 5 }) {
          Button('Esc')
            .height(42)
            .fontSize(14)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .border({ width: 1, color: '#334155' })
            .borderRadius(10)
            .padding({ left: 9, right: 9 })
            .onClick(() => this.sendKey('escape', []))

          Button('Tab')
            .height(42)
            .fontSize(14)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .border({ width: 1, color: '#334155' })
            .borderRadius(10)
            .padding({ left: 9, right: 9 })
            .onClick(() => this.sendKey('tab', []))

          Button('⌃C')
            .height(42)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .backgroundColor('#991B1B')
            .fontColor('#FEF2F2')
            .border({ width: 1, color: '#DC2626' })
            .borderRadius(10)
            .padding({ left: 9, right: 9 })
            .onClick(() => this.sendKey('c', ['ctrl']))

          Divider()
            .vertical(true)
            .height(24)
            .color('#334155')

          Button('←')
            .height(42)
            .fontSize(16)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .border({ width: 1, color: '#334155' })
            .borderRadius(10)
            .padding({ left: 11, right: 11 })
            .onClick(() => this.sendKey('left', []))

          Button('↑')
            .height(42)
            .fontSize(16)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .border({ width: 1, color: '#334155' })
            .borderRadius(10)
            .padding({ left: 11, right: 11 })
            .onClick(() => this.sendKey('up', []))

          Button('↓')
            .height(42)
            .fontSize(16)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .border({ width: 1, color: '#334155' })
            .borderRadius(10)
            .padding({ left: 11, right: 11 })
            .onClick(() => this.sendKey('down', []))

          Button('→')
            .height(42)
            .fontSize(16)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .border({ width: 1, color: '#334155' })
            .borderRadius(10)
            .padding({ left: 11, right: 11 })
            .onClick(() => this.sendKey('right', []))

          Divider()
            .vertical(true)
            .height(24)
            .color('#334155')

          Button('⌫')
            .height(42)
            .fontSize(16)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .border({ width: 1, color: '#334155' })
            .borderRadius(10)
            .padding({ left: 11, right: 11 })
            .onClick(() => this.sendKey('backspace', []))

          Button('Enter ↵')
            .height(42)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .backgroundColor('#1D4ED8')
            .fontColor('#FFFFFF')
            .border({ width: 1, color: '#3B82F6' })
            .borderRadius(10)
            .padding({ left: 10, right: 10 })
            .onClick(() => this.sendKey('enter', []))

          Button('右键')
            .height(42)
            .fontSize(14)
            .backgroundColor('#1E293B')
            .fontColor('#E2E8F0')
            .border({ width: 1, color: '#334155' })
            .borderRadius(10)
            .padding({ left: 9, right: 9 })
            .onClick(() => this.rightClick())
        }
        .alignItems(VerticalAlign.Center)
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .height(42)
    }
    .width(this.panelWidth)
    .padding(8)
    .backgroundColor('#0F172A')
    .border({ width: 1, color: '#334155' })
    .borderRadius(12)
    .onTouch((event: TouchEvent) => event.stopPropagation())
    .onMouse((event: MouseEvent) => event.stopPropagation())
  }
}
