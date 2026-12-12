#import <Foundation/Foundation.h>

// v6.5：往当前前台 App 的光标处"按一次 Cmd+V"。
// 走 IOHIDEvent 合成硬件键盘事件，UIKit 会当成粘贴处理；
// 没有焦点输入框 / 自绘编辑区不吃这个事件时，剪贴板里的文字仍在，用户手动粘贴即可。

BOOL RFInjectPaste(void);   // 合成 ⌘V，投递成功返回 YES（不代表目标 App 一定接收）

/// v6.9：走辅助功能（AX）把文字插到当前光标处（设置 AXSelectedText，等于在光标处插入）。
/// 找到焦点元素并写成功才返回 YES。
BOOL RFInjectSelectedText(NSString *text);

/// v7.1：针对前台 App 的 AX 元素再试一次（系统级被拒时用）
BOOL RFInjectSelectedTextViaApp(NSString *text);