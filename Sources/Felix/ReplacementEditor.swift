import AppKit

@MainActor
final class ReplacementEditor: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let table = NSTableView()
    private let removeButton = NSButton(title: "\u{2212}", target: nil, action: nil)
    private var rows: [TypingProfile.ReplacementRow]

    init(rows: [TypingProfile.ReplacementRow]) {
        self.rows = rows
        super.init(frame: NSRect(x: 0, y: 0, width: 480, height: 245))

        for (title, width) in [("Shortcut", 175.0), ("Replacement", 275.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(title))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = NSTableHeaderView()
        table.rowHeight = 24
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Personal Replacements")

        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let addButton = NSButton(title: "+", target: self, action: #selector(addRow))
        addButton.setAccessibilityLabel("Add Replacement")
        addButton.toolTip = "Add Replacement"
        removeButton.target = self
        removeButton.action = #selector(removeRow)
        removeButton.isEnabled = false
        removeButton.setAccessibilityLabel("Remove Selected Replacement")
        removeButton.toolTip = "Remove Selected Replacement"

        let controls = NSStackView(views: [addButton, removeButton])
        controls.spacing = 4
        controls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controls)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: controls.topAnchor, constant: -6),
            controls.leadingAnchor.constraint(equalTo: leadingAnchor),
            controls.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func validatedReplacements() throws -> [String: String] {
        window?.makeFirstResponder(nil)
        return try TypingProfile.validatedReplacements(rows)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column else { return nil }
        let field = NSTextField(string: column === table.tableColumns.first
            ? rows[row].shortcut : rows[row].replacement)
        field.isEditable = true
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.placeholderString = column.title
        field.setAccessibilityLabel(column.title)
        field.delegate = self
        return field
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField,
              let editor = field.currentEditor() as? NSTextView else { return }
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        let row = table.row(for: field)
        if rows.indices.contains(row) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        let row = table.row(for: field)
        guard rows.indices.contains(row) else { return }
        let value = field.currentEditor()?.string ?? field.stringValue
        if table.column(for: field) == 0 {
            rows[row].shortcut = value
        } else {
            rows[row].replacement = value
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        removeButton.isEnabled = table.selectedRow >= 0
    }

    @objc private func addRow() {
        window?.makeFirstResponder(nil)
        let row = rows.count
        rows.append(.init(shortcut: "", replacement: ""))
        let indexes = IndexSet(integer: row)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        table.insertRows(at: indexes, withAnimation: reduceMotion ? [] : .slideDown)
        table.selectRowIndexes(indexes, byExtendingSelection: false)
        table.scrollRowToVisible(row)
        if let field = table.view(atColumn: 0, row: row, makeIfNecessary: true) {
            window?.makeFirstResponder(field)
        }
    }

    @objc private func removeRow() {
        let row = table.selectedRow
        guard rows.indices.contains(row) else { return }
        window?.makeFirstResponder(nil)
        rows.remove(at: row)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        table.removeRows(at: IndexSet(integer: row), withAnimation: reduceMotion ? [] : .slideUp)
        if rows.isEmpty {
            removeButton.isEnabled = false
        } else {
            table.selectRowIndexes(IndexSet(integer: min(row, rows.count - 1)), byExtendingSelection: false)
        }
    }
}
