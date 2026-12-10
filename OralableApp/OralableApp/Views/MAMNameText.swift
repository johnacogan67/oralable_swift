//
//  MAMNameText.swift
//  MAMDiagnostics
//
//  Product name in Courier New. The A is brand red on a color surface.
//  Pass colorTheA: false when the surface has only one color.
//  Leave the A black inside sentences, file names, and the Bluetooth name.
//

import SwiftUI

enum MAMBrand {
    /// Same red as the pulse on the app icon.
    static let red = MAMColor.red
    static let courier = "Courier New"
    static let tagline = "Handle the truth"
}

struct MAMLetters: View {
    var prefix: String = ""
    var suffix: String = ""
    var colorTheA: Bool = true

    var body: some View {
        Text(prefix)
            + Text("M")
            + Text("A").foregroundColor(colorTheA ? MAMBrand.red : .primary)
            + Text("M")
            + Text(suffix)
    }
}

struct MAMNameText: View {
    var prefix: String = ""
    var suffix: String = ""
    var colorTheA: Bool = true

    var body: some View {
        MAMLetters(prefix: prefix, suffix: suffix, colorTheA: colorTheA)
            .font(.custom(MAMBrand.courier, size: 15, relativeTo: .body))
            .accessibilityLabel(prefix + "MAM" + suffix)
    }
}

struct MAMWordmark: View {
    var colorTheA: Bool = true
    var pointSize: CGFloat = 56

    var body: some View {
        MAMLetters(colorTheA: colorTheA)
            .font(.custom(MAMBrand.courier, size: pointSize))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("MAM")
            .accessibilityIdentifier("MAMMark")
    }
}

struct MAMTagline: View {
    var pointSize: CGFloat = 20

    var body: some View {
        Text(MAMBrand.tagline)
            .font(.custom(MAMBrand.courier, size: pointSize))
            .tracking(pointSize * 0.14)
            .foregroundColor(.primary)
    }
}
