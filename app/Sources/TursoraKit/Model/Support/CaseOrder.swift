extension CaseIterable where Self: Equatable {
    /// Every case, those in `first` ahead of the rest: an order of its own for a
    /// menu that a new case still appears in.
    static func allCases(startingWith first: Self...) -> [Self] { first + allCases.filter { !first.contains($0) } }
}
