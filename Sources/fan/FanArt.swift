import Foundation

/// A five-blade fan drawn with text, one string per row. Columns are half as wide as rows are tall.
func fanArt(radius: Double, angle: Double, style: Style = .current) -> [String] {
    let shades = Array(".:-=+*#"), center = Int(radius.rounded(.up))
    return (-center...center).map { y in
        (-2 * center...2 * center).map { x -> String in
            let dx = Double(x) / 2, dy = Double(y), distance = hypot(dx, dy)
            if distance > radius { return " " }
            if distance > radius - 0.9 { return style.fan("·", at: 0, strength: 0.15) }
            if distance < radius * 0.15 { return style.paint(distance < radius * 0.08 ? "●" : "o", .accent) }
            let blade = cos(5 * (atan2(dy, dx) - angle) + distance * 5.7 / radius) * 1.1 + 0.1
            guard blade > 0, distance < radius - 1.2 else { return " " }
            let shade = shades[min(Int(blade * 6), shades.count - 1)]
            return style.fan(shade, at: distance / radius, strength: 0.35 + 0.5 * min(blade, 1))
        }.joined()
    }
}

extension Style {
    /// Blue at the hub to purple at the tips, dimmed so the readings stay in front.
    func fan(_ character: Character, at position: Double, strength: Double) -> String {
        guard enabled else { return String(character) }
        guard trueColor else { return paint(String(character), strength < 0.5 ? .dim : .accent) }
        let mix = { (from: Double, to: Double) in Int((from + (to - from) * position) * strength) }
        return "\u{1B}[38;2;\(mix(88, 187));\(mix(146, 116));\(mix(255, 247))m\(character)\u{1B}[0m"
    }
}
