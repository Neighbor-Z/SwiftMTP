import Foundation

struct MTPDeviceInfo: Codable, Identifiable, Hashable {
    let vendorId: UInt16
    let productId: UInt16
    let serialNumber: String
    let manufacturer: String
    let model: String
    
    /// Unique identifier used for directed connections in the Go backend.
    /// Format: "vendorId|productId|serialNumber"
    var id: String {
        return "\(vendorId)|\(productId)|\(serialNumber)"
    }
    
    /// User-friendly name to display in the UI.
    var displayName: String {
        if model.isEmpty && manufacturer.isEmpty {
            return String(localized: "Unknown Device")
        }
        if model.isEmpty {
            return manufacturer
        }
        if manufacturer.isEmpty {
            return model
        }
//        return "\(manufacturer) \(model)"
        return "\(model)"
    }
}

// USB descriptors may be absent. gomtp omits empty strings from discovery.
extension MTPDeviceInfo {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        vendorId = try fields.decode(UInt16.self, forKey: .vendorId)
        productId = try fields.decode(UInt16.self, forKey: .productId)
        serialNumber = try fields.decodeIfPresent(String.self, forKey: .serialNumber) ?? ""
        manufacturer = try fields.decodeIfPresent(String.self, forKey: .manufacturer) ?? ""
        model = try fields.decodeIfPresent(String.self, forKey: .model) ?? ""
    }
}
