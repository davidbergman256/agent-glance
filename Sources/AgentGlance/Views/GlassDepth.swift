import SwiftUI

extension View {
    /// What makes the panel read as a piece of glass floating over the desktop rather than a
    /// flat tint: a soft shadow under its shape (cut out underneath, so it never darkens the
    /// glass itself) and a fine lit rim, brighter along the top edge where the light falls.
    /// Both follow the shape, so they morph with it between pill and list.
    func glassDepth<S: InsettableShape>(_ shape: S) -> some View {
        background {
            shape
                .fill(.black)
                .shadow(color: .black.opacity(0.32), radius: 14, y: 7)
                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                .mask {
                    Rectangle()
                        .padding(-Theme.shadowMargin)
                        .overlay { shape.fill(.black).blendMode(.destinationOut) }
                        .compositingGroup()
                }
                .allowsHitTesting(false)
        }
        .overlay {
            shape
                .strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.32), .white.opacity(0.07), .white.opacity(0.14)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }
}
