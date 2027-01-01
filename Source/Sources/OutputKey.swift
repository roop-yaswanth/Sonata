import Foundation
import Security
import CryptoKit

/// Create the private credential on the receiving Mac. The installed driver
/// gets only its fingerprint. No user-specific key travels in Sonata.app.
enum OutputKey {
    static let bridge=Bundle.main.resourceURL!.appendingPathComponent("Bridge")
    static let python=bridge.appendingPathComponent("Runtime/bin/python3.13")
    enum Result { case ready(Data), error(String) }

    private static func load() -> Data? {
        let item:[String:Any]=[
            kSecClass as String:kSecClassGenericPassword,
            kSecAttrService as String:"local.sonata.musicbridge.output",
            kSecAttrAccount as String:"local-device-v1"]
        var query=item
        query[kSecReturnData as String]=true
        query[kSecMatchLimit as String]=kSecMatchLimitOne
        var value:CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary,&value) {
        case errSecSuccess:
            guard let key=value as? Data,key.count==32 else{return nil}
            return key
        case errSecItemNotFound:
            var bytes=[UInt8](repeating:0,count:32)
            guard SecRandomCopyBytes(kSecRandomDefault,bytes.count,&bytes)==errSecSuccess else{return nil}
            var record=item
            record[kSecAttrLabel as String]="Sonata · Local 7.1.4 output"
            record[kSecValueData as String]=Data(bytes)
            guard SecItemAdd(record as CFDictionary,nil)==errSecSuccess else{return nil}
            return Data(bytes)
        default:return nil
        }
    }

    static func removeDriver() -> Bool {
        var code:SecCode?
        guard SecCodeCopySelf([], &code)==errSecSuccess,let code,
              SecCodeCheckValidity(code,[],nil)==errSecSuccess else{return false}
        let p=Process()
        p.executableURL=python
        p.arguments=["-ISB",bridge.appendingPathComponent("driver.pyc").path,"remove"]
        p.environment=["PATH":"/usr/bin:/bin:/usr/sbin:/sbin","TMPDIR":NSTemporaryDirectory(),"HOME":NSHomeDirectory()]
        p.standardInput=FileHandle.nullDevice
        do {try p.run();p.waitUntilExit()} catch {return false}
        return p.terminationReason == .exit && p.terminationStatus==0 &&
            !FileManager.default.fileExists(atPath:Controller.driverPath)
    }

    static func prepare() -> Result {
        var code:SecCode?
        guard SecCodeCopySelf([], &code)==errSecSuccess,let code,
              SecCodeCheckValidity(code,[],nil)==errSecSuccess else {
            return .error("Sonata could not verify its files. Use an intact copy of the app.")
        }
        guard let key=load() else{return .error("Unlock your login Keychain and retry setup.")}
        let p=Process(),input=Pipe()
        p.executableURL=python
        p.arguments=["-ISB",bridge.appendingPathComponent("driver.pyc").path,"setup"]
        p.environment=["PATH":"/usr/bin:/bin:/usr/sbin:/sbin","TMPDIR":NSTemporaryDirectory(),"HOME":NSHomeDirectory()]
        p.standardInput=input
        do {
            try p.run()
            try input.fileHandleForWriting.write(contentsOf:Data(SHA256.hash(data:key)))
            try input.fileHandleForWriting.close()
            p.waitUntilExit()
        } catch {
            try? input.fileHandleForWriting.close()
            return .error("Cannot launch the bundled installer. Check the app and retry.")
        }
        guard p.terminationReason == .exit else{return .error("The installer stopped. Retry setup.")}
        if p.terminationStatus==10 {
            // Core Audio restarts after the installer commits the device.
            Thread.sleep(forTimeInterval:3)
            for _ in 0..<30 {
                let check=Process(),result=Pipe()
                check.executableURL=bridge.appendingPathComponent("PCM/route")
                check.arguments=["inspect"]
                check.standardOutput=result
                do {
                    try check.run()
                    check.waitUntilExit()
                    let data=result.fileHandleForReading.readDataToEndOfFile()
                    if let state=try JSONSerialization.jsonObject(with:data) as? [String:Any],
                       state["ready"] as? Bool == true {return .ready(key)}
                }catch{}
                Thread.sleep(forTimeInterval:0.6)
            }
            return .error("The driver was installed. Wait for Mac audio to restart, then retry.")
        }
        guard p.terminationStatus==0 else {
            return .error("Check administrator approval and retry. A different paired driver must be removed by its owner.")
        }
        return .ready(key)
    }
}
