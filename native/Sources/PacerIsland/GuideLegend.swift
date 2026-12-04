import SwiftUI

/// What a guide picture's numbered pins point at, three to a row. Clicking
/// one picks it; the picked one fills. The welcome guide and Help share it.
struct GuideLegend: View {
    struct Item: Hashable {
        let title: String
        let detail: String
    }

    let items: [Item]
    /// The picked item, counted from 0.
    let focus: Int?
    var columnSpacing: CGFloat = 10
    var rowSpacing: CGFloat = 13
    var itemPadding: CGFloat = 8
    let pick: (Int) -> Void

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: columnSpacing, alignment: .topLeading), count: 3),
                  alignment: .leading, spacing: rowSpacing) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                Button { pick(index) } label: {
                    HStack(alignment: .top, spacing: 9) {
                        GuideNumber(number: index + 1, active: focus == index)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.system(size: 13, weight: .semibold))
                            Text(item.detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, itemPadding)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .background(MainPalette.fill.opacity(focus == index ? 1 : 0), in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(focus == index ? .isSelected : [])
            }
        }
    }
}

/// A guide's number: filled with the accent while its part is shown. On a
/// picture it sits on a dark gray disc, so it reads over the wallpaper too.
struct GuideNumber: View {
    let number: Int
    let active: Bool
    var onPicture = false
    @Environment(\.pacerAccent) private var accent

    var body: some View {
        Text(number.formatted()).font(.system(size: onPicture ? 11.5 : 11, weight: .bold))
            .foregroundStyle(active || onPicture ? Color.white : .primary)
            .frame(width: 18, height: 18)
            .background {
                ZStack {
                    Circle().fill(onPicture ? Color(white: 0.23) : MainPalette.button)
                    Circle().fill(accent).opacity(active ? 1 : 0)
                }
            }
            .accessibilityHidden(true)
    }
}
