import AppKit

/// The menu of a right click on the list's header. Finder puts the same two
/// things there: the optional columns and "Calculate all sizes".
final class ListHeaderMenu: NSMenu, NSMenuDelegate {
    private weak var pane: BrowserViewController?

    init(pane: BrowserViewController) {
        self.pane = pane
        super.init(title: "")
        delegate = self
    }
    required init(coder: NSCoder) { fatalError() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        removeAllItems()
        guard let settings = pane?.viewSettings else { return }
        for column in ListColumn.optional {
            let isVisible = settings.isColumnVisible(column)
            addRow(column.title, checked: isVisible) { settings.setColumn(column, visible: !isVisible) }
        }
        addItem(.separator())
        let calculates = settings.properties.calculateAllSizes
        addRow("Calculate all sizes", enabled: settings.canCalculateAllSizes, checked: calculates) {
            settings.setCalculatesAllSizes(!calculates)
        }
    }
}
