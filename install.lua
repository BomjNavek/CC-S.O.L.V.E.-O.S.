-- S.O.L.V.E. O.S. installer for CC:Tweaked / CraftOS
-- Downloads solve_os.zip from the project's GitHub repository and extracts it
-- to /solve_os. Supports ZIP methods 0 (stored) and 8 (DEFLATE), without
-- requiring an external unzip program.

local REPO_ZIP_URL = "https://raw.githubusercontent.com/BomjNavek/CC-S.O.L.V.E.-O.S./main/solve_os.zip"
local TARGET = "/solve_os"
local TEMP = "/.solve_os_installer_tmp"
local PAYLOAD = TEMP .. "/payload"
local FINAL_STAGE = TEMP .. "/final"

local MAX_ZIP_SIZE = 2 * 1024 * 1024
local MAX_FILE_SIZE = 2 * 1024 * 1024
local MAX_TOTAL_SIZE = 8 * 1024 * 1024
local MAX_FILES = 400
local rollbackBackup = nil

local function fail(message)
    error(message, 0)
end

local function u16(data, p)
    local a, b = data:byte(p, p + 1)
    if not b then fail("Unexpected end of ZIP data") end
    return a + b * 256
end

local function u32(data, p)
    local a, b, c, d = data:byte(p, p + 3)
    if not d then fail("Unexpected end of ZIP data") end
    return a + b * 256 + c * 65536 + d * 16777216
end

local function findEndRecord(data)
    local signature = "PK" .. string.char(5, 6)
    local first = math.max(1, #data - 65557)
    for p = #data - 21, first, -1 do
        if data:sub(p, p + 3) == signature then
            local commentLength = u16(data, p + 20)
            if p + 21 + commentLength <= #data then
                return p
            end
        end
    end
    fail("ZIP end record not found. The download may not be a ZIP archive.")
end

local function reverseBits(value, count)
    local reversed = 0
    for _ = 1, count do
        reversed = reversed * 2 + (value % 2)
        value = math.floor(value / 2)
    end
    return reversed
end

local function makeBitReader(data)
    local bitPosition = 0

    local function readBits(count)
        local value = 0
        local multiplier = 1
        for _ = 1, count do
            local bytePosition = math.floor(bitPosition / 8) + 1
            local byte = data:byte(bytePosition)
            if not byte then fail("Truncated DEFLATE stream") end
            local bit = math.floor(byte / (2 ^ (bitPosition % 8))) % 2
            value = value + bit * multiplier
            multiplier = multiplier * 2
            bitPosition = bitPosition + 1
        end
        return value
    end

    local function alignByte()
        bitPosition = math.ceil(bitPosition / 8) * 8
    end

    local function readAlignedBytes(count)
        alignByte()
        local first = math.floor(bitPosition / 8) + 1
        local last = first + count - 1
        local value = data:sub(first, last)
        if #value ~= count then fail("Truncated stored DEFLATE block") end
        bitPosition = bitPosition + count * 8
        return value
    end

    return readBits, alignByte, readAlignedBytes
end

local function buildHuffman(lengths)
    local counts = {}
    local maxLength = 0
    for symbol = 1, #lengths do
        local length = lengths[symbol]
        if length and length > 0 then
            counts[length] = (counts[length] or 0) + 1
            if length > maxLength then maxLength = length end
        end
    end
    if maxLength == 0 then fail("Invalid empty Huffman tree") end

    local nextCode = {}
    local code = 0
    for bits = 1, maxLength do
        code = (code + (counts[bits - 1] or 0)) * 2
        nextCode[bits] = code
    end

    local tables = {}
    for bits = 1, maxLength do tables[bits] = {} end

    for symbol = 1, #lengths do
        local length = lengths[symbol]
        if length and length > 0 then
            local current = nextCode[length]
            nextCode[length] = current + 1
            tables[length][reverseBits(current, length)] = symbol - 1
        end
    end

    return tables, maxLength
end

local function decodeSymbol(readBits, tree, maxLength)
    local code = 0
    local multiplier = 1
    for length = 1, maxLength do
        code = code + readBits(1) * multiplier
        local symbol = tree[length][code]
        if symbol ~= nil then return symbol end
        multiplier = multiplier * 2
    end
    fail("Invalid Huffman code in DEFLATE stream")
end

local FIXED_LITERAL_LENGTHS = {}
for symbol = 0, 287 do
    local length
    if symbol <= 143 then length = 8
    elseif symbol <= 255 then length = 9
    elseif symbol <= 279 then length = 7
    else length = 8 end
    FIXED_LITERAL_LENGTHS[symbol + 1] = length
end

local FIXED_DISTANCE_LENGTHS = {}
for symbol = 0, 31 do FIXED_DISTANCE_LENGTHS[symbol + 1] = 5 end

local LENGTH_BASE = {
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13,
    15, 17, 19, 23, 27, 31, 35, 43, 51, 59,
    67, 83, 99, 115, 131, 163, 195, 227, 258
}
local LENGTH_EXTRA = {
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1,
    1, 1, 2, 2, 2, 2, 3, 3, 3, 3,
    4, 4, 4, 4, 5, 5, 5, 5, 0
}
local DISTANCE_BASE = {
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25,
    33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
    1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289,
    16385, 24577
}
local DISTANCE_EXTRA = {
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3,
    4, 4, 5, 5, 6, 6, 7, 7, 8, 8,
    9, 9, 10, 10, 11, 11, 12, 12, 13, 13
}

local function inflateRaw(data, expectedSize)
    local readBits, _, readAlignedBytes = makeBitReader(data)
    local outputBlocks = {}
    local currentBlock = {}
    local window = {}
    local outputSize = 0

    local function appendByte(byte)
        outputSize = outputSize + 1
        if outputSize > expectedSize or outputSize > MAX_FILE_SIZE then
            fail("DEFLATE output is larger than the ZIP entry declares")
        end
        window[((outputSize - 1) % 32768) + 1] = byte
        currentBlock[#currentBlock + 1] = string.char(byte)
        if #currentBlock >= 4096 then
            outputBlocks[#outputBlocks + 1] = table.concat(currentBlock)
            currentBlock = {}
        end
    end

    local function readDynamicTrees()
        local literalCount = readBits(5) + 257
        local distanceCount = readBits(5) + 1
        local codeLengthCount = readBits(4) + 4
        local order = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 }
        local codeLengths = {}
        for i = 1, 19 do codeLengths[i] = 0 end
        for i = 1, codeLengthCount do
            codeLengths[order[i] + 1] = readBits(3)
        end

        local codeTree, codeMax = buildHuffman(codeLengths)
        local allLengths = {}
        local total = literalCount + distanceCount
        while #allLengths < total do
            local symbol = decodeSymbol(readBits, codeTree, codeMax)
            if symbol <= 15 then
                allLengths[#allLengths + 1] = symbol
            elseif symbol == 16 then
                if #allLengths == 0 then fail("Invalid repeat in DEFLATE code lengths") end
                local repeatCount = readBits(2) + 3
                local previous = allLengths[#allLengths]
                for _ = 1, repeatCount do allLengths[#allLengths + 1] = previous end
            elseif symbol == 17 then
                local repeatCount = readBits(3) + 3
                for _ = 1, repeatCount do allLengths[#allLengths + 1] = 0 end
            elseif symbol == 18 then
                local repeatCount = readBits(7) + 11
                for _ = 1, repeatCount do allLengths[#allLengths + 1] = 0 end
            else
                fail("Invalid DEFLATE code-length symbol")
            end
            if #allLengths > total then fail("DEFLATE code-length table overflow") end
        end

        local literalLengths, distanceLengths = {}, {}
        for i = 1, literalCount do literalLengths[i] = allLengths[i] end
        for i = 1, distanceCount do distanceLengths[i] = allLengths[literalCount + i] end
        if not literalLengths[257] then fail("Missing DEFLATE end-of-block code") end
        local literalTree, literalMax = buildHuffman(literalLengths)
        local distanceTree, distanceMax = buildHuffman(distanceLengths)
        return literalTree, literalMax, distanceTree, distanceMax
    end

    local finished = false
    while not finished do
        finished = readBits(1) == 1
        local blockType = readBits(2)

        if blockType == 0 then
            local rawLengthBytes = readAlignedBytes(4)
            local length = rawLengthBytes:byte(1) + rawLengthBytes:byte(2) * 256
            local inverse = rawLengthBytes:byte(3) + rawLengthBytes:byte(4) * 256
            if (length + inverse) ~= 65535 then fail("Invalid stored DEFLATE block length") end
            local raw = readAlignedBytes(length)
            for i = 1, #raw do appendByte(raw:byte(i)) end

        elseif blockType == 1 or blockType == 2 then
            local literalTree, literalMax
            local distanceTree, distanceMax
            if blockType == 1 then
                literalTree, literalMax = buildHuffman(FIXED_LITERAL_LENGTHS)
                distanceTree, distanceMax = buildHuffman(FIXED_DISTANCE_LENGTHS)
            else
                literalTree, literalMax, distanceTree, distanceMax = readDynamicTrees()
            end

            while true do
                local symbol = decodeSymbol(readBits, literalTree, literalMax)
                if symbol < 256 then
                    appendByte(symbol)
                elseif symbol == 256 then
                    break
                elseif symbol >= 257 and symbol <= 285 then
                    local lengthIndex = symbol - 256
                    local length = LENGTH_BASE[lengthIndex] + readBits(LENGTH_EXTRA[lengthIndex])
                    local distanceSymbol = decodeSymbol(readBits, distanceTree, distanceMax)
                    if distanceSymbol > 29 then fail("Reserved DEFLATE distance symbol") end
                    local distance = DISTANCE_BASE[distanceSymbol + 1] + readBits(DISTANCE_EXTRA[distanceSymbol + 1])
                    if distance > outputSize or distance > 32768 then
                        fail("Invalid DEFLATE back-reference")
                    end
                    for _ = 1, length do
                        local byte = window[((outputSize - distance) % 32768) + 1]
                        if not byte then fail("Invalid DEFLATE history reference") end
                        appendByte(byte)
                    end
                else
                    fail("Reserved DEFLATE literal/length symbol")
                end
            end
        else
            fail("Unsupported DEFLATE block type")
        end
    end

    outputBlocks[#outputBlocks + 1] = table.concat(currentBlock)
    local result = table.concat(outputBlocks)
    if #result ~= expectedSize then
        fail("Extracted file size does not match ZIP metadata")
    end
    return result
end

local CRC_TABLE = {}
for n = 0, 255 do
    local c = n
    for _ = 1, 8 do
        if c % 2 == 1 then
            c = bit32.bxor(bit32.rshift(c, 1), 0xEDB88320)
        else
            c = bit32.rshift(c, 1)
        end
    end
    CRC_TABLE[n] = c
end

local function crc32(data)
    local crc = 0xFFFFFFFF
    for i = 1, #data do
        local index = bit32.band(bit32.bxor(crc, data:byte(i)), 0xFF)
        crc = bit32.bxor(bit32.rshift(crc, 8), CRC_TABLE[index])
    end
    return bit32.bnot(crc)
end

local function safeZipPath(name)
    if name == "" or name:find("%z") then return nil end
    name = name:gsub("\\", "/")
    if name:sub(1, 1) == "/" or name:match("^[A-Za-z]:") then
        fail("ZIP contains an absolute path: " .. name)
    end
    local parts = {}
    for part in name:gmatch("[^/]+") do
        if part == ".." then
            fail("ZIP contains a parent-directory path: " .. name)
        elseif part ~= "." and part ~= "" then
            parts[#parts + 1] = part
        end
    end
    if #parts == 0 then return nil end
    return table.concat(parts, "/")
end

local function parseZip(data)
    if #data < 22 then fail("Downloaded file is too small to be a ZIP archive") end
    local endRecord = findEndRecord(data)
    local diskNumber = u16(data, endRecord + 4)
    local centralDisk = u16(data, endRecord + 6)
    local diskEntries = u16(data, endRecord + 8)
    local totalEntries = u16(data, endRecord + 10)
    local centralSize = u32(data, endRecord + 12)
    local centralOffset = u32(data, endRecord + 16)

    if diskNumber ~= 0 or centralDisk ~= 0 or diskEntries ~= totalEntries then
        fail("Multi-disk ZIP archives are not supported")
    end
    if totalEntries == 0xFFFF or centralSize == 0xFFFFFFFF or centralOffset == 0xFFFFFFFF then
        fail("ZIP64 archives are not supported by this installer")
    end
    if totalEntries > MAX_FILES then fail("ZIP contains too many entries") end
    if centralOffset + centralSize > #data then fail("ZIP central directory is outside the archive") end

    local entries = {}
    local position = centralOffset + 1
    local totalUncompressed = 0
    for _ = 1, totalEntries do
        if data:sub(position, position + 3) ~= "PK\001\002" then
            fail("Invalid ZIP central directory")
        end
        local flags = u16(data, position + 8)
        local method = u16(data, position + 10)
        local crc = u32(data, position + 16)
        local compressedSize = u32(data, position + 20)
        local uncompressedSize = u32(data, position + 24)
        local nameLength = u16(data, position + 28)
        local extraLength = u16(data, position + 30)
        local commentLength = u16(data, position + 32)
        local localOffset = u32(data, position + 42)
        local name = data:sub(position + 46, position + 45 + nameLength)

        if bit32.band(flags, 1) ~= 0 then fail("Encrypted ZIP entries are not supported") end
        if method ~= 0 and method ~= 8 then fail("Unsupported ZIP compression method: " .. method) end
        if uncompressedSize > MAX_FILE_SIZE then fail("A ZIP entry exceeds the per-file size limit") end
        totalUncompressed = totalUncompressed + uncompressedSize
        if totalUncompressed > MAX_TOTAL_SIZE then fail("ZIP expands beyond the installer size limit") end

        local safeName = safeZipPath(name)
        if safeName then
            entries[#entries + 1] = {
                name = safeName,
                isDirectory = name:sub(-1) == "/" or name:sub(-1) == "\\",
                flags = flags,
                method = method,
                crc = crc,
                compressedSize = compressedSize,
                uncompressedSize = uncompressedSize,
                localOffset = localOffset,
            }
        end

        position = position + 46 + nameLength + extraLength + commentLength
    end

    return entries
end

local function extractEntry(zipData, entry, root)
    local destination = fs.combine(root, entry.name)
    if entry.isDirectory then
        fs.makeDir(destination)
        return
    end

    local header = entry.localOffset + 1
    if zipData:sub(header, header + 3) ~= "PK\003\004" then
        fail("Invalid local ZIP header for " .. entry.name)
    end
    local localNameLength = u16(zipData, header + 26)
    local localExtraLength = u16(zipData, header + 28)
    local dataStart = header + 30 + localNameLength + localExtraLength
    local dataEnd = dataStart + entry.compressedSize - 1
    if dataStart < 1 or dataEnd > #zipData then fail("ZIP entry data is truncated: " .. entry.name) end
    local compressed = zipData:sub(dataStart, dataEnd)

    local contents
    if entry.method == 0 then
        contents = compressed
        if #contents ~= entry.uncompressedSize then fail("Stored ZIP entry has an invalid size") end
    else
        contents = inflateRaw(compressed, entry.uncompressedSize)
    end

    if crc32(contents) ~= entry.crc then
        fail("CRC check failed for " .. entry.name .. ". The ZIP may be damaged.")
    end

    fs.makeDir(fs.getDir(destination))
    local handle = fs.open(destination, "w")
    if not handle then fail("Cannot create file: " .. destination) end
    local ok, writeError = pcall(handle.write, contents)
    handle.close()
    if not ok then fail("Cannot write " .. destination .. ": " .. tostring(writeError)) end
end

local function containsRequiredFiles(path)
    return fs.exists(fs.combine(path, "solve/kernel/kernel.lua"))
        and fs.exists(fs.combine(path, "solve/config.lua"))
end

local function findContentRoot(path, depth)
    if containsRequiredFiles(path) then return path end
    if depth <= 0 then return nil end

    local found = nil
    for _, name in ipairs(fs.list(path)) do
        local child = fs.combine(path, name)
        if fs.isDir(child) then
            local candidate = findContentRoot(child, depth - 1)
            if candidate then
                if found then fail("ZIP contains more than one possible S.O.L.V.E. O.S. root") end
                found = candidate
            end
        end
    end
    return found
end

local function chooseBackupPath()
    local candidate = "/solve_os_backup"
    local suffix = 1
    while fs.exists(candidate) do
        candidate = "/solve_os_backup_" .. suffix
        suffix = suffix + 1
    end
    return candidate
end

local function downloadZip()
    print("Downloading S.O.L.V.E. O.S. ZIP from GitHub...")
    local response, message = http.get(REPO_ZIP_URL, nil, true)
    if not response then fail("Download failed: " .. tostring(message)) end

    if response.getResponseCode then
        local code, status = response.getResponseCode()
        if code ~= 200 then
            response.close()
            fail("GitHub returned HTTP " .. tostring(code) .. " " .. tostring(status))
        end
    end

    local chunks = {}
    local currentChunk = {}
    local total = 0
    while true do
        local byte = response.read()
        if byte == nil then break end
        total = total + 1
        if total > MAX_ZIP_SIZE then
            response.close()
            fail("ZIP download exceeds the 2 MiB safety limit")
        end
        currentChunk[#currentChunk + 1] = string.char(byte)
        if #currentChunk >= 4096 then
            chunks[#chunks + 1] = table.concat(currentChunk)
            currentChunk = {}
        end
    end
    response.close()

    chunks[#chunks + 1] = table.concat(currentChunk)
    local data = table.concat(chunks)
    if #data < 4 or data:sub(1, 2) ~= "PK" then
        fail("GitHub did not return a ZIP file. Check the repository URL and file name.")
    end
    print("Downloaded " .. #data .. " bytes.")
    return data
end

local function install()
    if not fs or not http or not bit32 then
        fail("This installer requires the standard CC:Tweaked fs, http and bit32 APIs.")
    end
    if not http.get then fail("HTTP API is unavailable. Enable HTTP in the CC:Tweaked config.") end

    if fs.exists(TARGET) then
        print(TARGET .. " already exists.")
        print("The installer will preserve it as a backup before replacing it.")
        write("Continue? [y/N]: ")
        local answer = (read() or ""):lower()
        if answer ~= "y" and answer ~= "yes" then
            print("Installation cancelled. Existing files were not changed.")
            return
        end
    end

    if fs.exists(TEMP) then fs.delete(TEMP) end
    fs.makeDir(PAYLOAD)

    local zipData = downloadZip()
    local entries = parseZip(zipData)
    if #entries == 0 then fail("The ZIP archive contains no files") end

    print("Extracting " .. #entries .. " ZIP entries...")
    for index, entry in ipairs(entries) do
        extractEntry(zipData, entry, PAYLOAD)
        if index % 20 == 0 then
            print("  " .. index .. "/" .. #entries .. " entries")
        end
    end

    local contentRoot = findContentRoot(PAYLOAD, 4)
    if not contentRoot then
        fail("Archive extracted, but solve/kernel/kernel.lua and solve/config.lua were not found")
    end

    fs.makeDir(FINAL_STAGE)
    for _, name in ipairs(fs.list(contentRoot)) do
        fs.move(fs.combine(contentRoot, name), fs.combine(FINAL_STAGE, name))
    end

    if not containsRequiredFiles(FINAL_STAGE) then
        fail("The extracted directory does not match the S.O.L.V.E. O.S. startup.lua layout")
    end

    local backupPath = nil
    if fs.exists(TARGET) then
        backupPath = chooseBackupPath()
        rollbackBackup = backupPath
        fs.move(TARGET, backupPath)
    end

    local moveOK, moveError = pcall(fs.move, FINAL_STAGE, TARGET)
    if not moveOK or not containsRequiredFiles(TARGET) then
        if fs.exists(TARGET) then pcall(fs.delete, TARGET) end
        if backupPath and fs.exists(backupPath) then
            local restored = pcall(fs.move, backupPath, TARGET)
            if restored then rollbackBackup = nil end
        end
        fail("Could not activate the installation: " .. tostring(moveError or "post-install check failed"))
    end

    fs.delete(TEMP)
    rollbackBackup = nil
    print("")
    print("S.O.L.V.E. O.S. was installed successfully to " .. TARGET)
    if backupPath then
        print("Previous installation preserved at: " .. backupPath)
    end
    print("Your existing /startup.lua was not changed.")
    print("Reboot the computer to start S.O.L.V.E. O.S.")
end

local ok, err = pcall(install)
if not ok then
    -- Restore only the backup created by this installation attempt.
    if rollbackBackup and fs and fs.exists and fs.exists(rollbackBackup) then
        if fs.exists(TARGET) then pcall(fs.delete, TARGET) end
        pcall(fs.move, rollbackBackup, TARGET)
    end
    if fs and fs.exists and fs.exists(TEMP) then pcall(fs.delete, TEMP) end
    printError("S.O.L.V.E. O.S. installation failed:")
    printError(tostring(err))
    printError("The installer did not modify /startup.lua.")
end
