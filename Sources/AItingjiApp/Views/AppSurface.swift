import AppKit
import SwiftUI

enum AppSurface {
    static let canvas = Color(nsColor: .windowBackgroundColor)
    static let content = Color(nsColor: .textBackgroundColor)
    static let cornerRadius: CGFloat = 16
}

struct AppGlassSurface: ViewModifier {
    var cornerRadius: CGFloat = AppSurface.cornerRadius

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }
}

private struct AppPrimaryAction: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.buttonStyle(.glassProminent)
        } else {
            content.buttonStyle(.borderedProminent)
        }
    }
}

extension View {
    func appPrimaryAction() -> some View {
        modifier(AppPrimaryAction())
    }
}
