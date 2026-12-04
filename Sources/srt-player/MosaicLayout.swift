//
//  MosaicLayout.swift
//  srt-player
//
//  Lays tiles out in a grid that fits the space it is given: as many
//  columns as it takes to keep rows and columns near equal in number,
//  every tile 16:9 and the same size, the whole centred.
//

import SwiftUI

struct MosaicLayout: Layout {

    var spacing = Theme.tileSpacing
    var aspectRatio = 16.0 / 9.0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let count = subviews.count
        guard count > 0 else { return }
        let columns = Int(Double(count).squareRoot().rounded(.up))
        let rows = Int((Double(count) / Double(columns)).rounded(.up))

        let widthForColumns = (bounds.width - spacing * Double(columns - 1)) / Double(columns)
        let heightForRows = (bounds.height - spacing * Double(rows - 1)) / Double(rows)
        let tileWidth = max(0, min(widthForColumns, heightForRows * aspectRatio))
        let tileHeight = tileWidth / aspectRatio

        let gridWidth = tileWidth * Double(columns) + spacing * Double(columns - 1)
        let gridHeight = tileHeight * Double(rows) + spacing * Double(rows - 1)
        let originX = bounds.minX + (bounds.width - gridWidth) / 2
        let originY = bounds.minY + (bounds.height - gridHeight) / 2

        for (index, subview) in subviews.enumerated() {
            let column = index % columns
            let row = index / columns
            let origin = CGPoint(x: originX + Double(column) * (tileWidth + spacing),
                                 y: originY + Double(row) * (tileHeight + spacing))
            subview.place(at: origin, proposal: ProposedViewSize(width: tileWidth, height: tileHeight))
        }
    }
}
