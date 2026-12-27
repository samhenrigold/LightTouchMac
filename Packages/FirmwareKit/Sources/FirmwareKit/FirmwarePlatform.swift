import Foundation

/// The property list as a dictionary that is mutable all the way down.
func mutablePlistDictionary(
    from data: Data,
    format: UnsafeMutablePointer<PropertyListSerialization.PropertyListFormat>? = nil
) throws -> NSMutableDictionary? {
    let raw = try PropertyListSerialization.propertyList(
        from: data,
        options: .mutableContainersAndLeaves,
        format: format
    )
    return raw as? NSMutableDictionary
}
