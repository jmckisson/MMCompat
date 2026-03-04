MMScript = {}

-- lpeg-based parser for MudMaster expressions containing @proc() calls and $variables.
-- Produces a list of typed segments which are then passed to codegenExpr to emit
-- correct Lua string-concatenation code.

local _lpeg = require("lpeg")
local _P, _R, _S, _C, _Ct, _Cc, _V = _lpeg.P, _lpeg.R, _lpeg.S, _lpeg.C, _lpeg.Ct, _lpeg.Cc, _lpeg.V

-- proc/var name: letter then alphanum or underscore
local _procName = _C(_R("az","AZ") * _R("az","AZ","09","__")^0)
local _varName  = _C(_R("az","AZ","__") * _R("az","AZ","09","__")^0)

-- arg content at paren-depth 0: not , or ), handles nested ()
local _argContent = _P{ "A",
    A = (_P"(" * _V"A" * _P")" + (1 - _S"(),"))^0
}
local _procArg  = _C(_argContent)
local _procArgs = _Ct(_procArg * (_P"," * _procArg)^0)

-- @Name(arg, ...)  captured as {"proc", name, args_table}
local _procCall = _Ct(_Cc("proc") * _P"@" * _procName * _P"(" * _procArgs * _P")")
-- $name           captured as {"var", name}
local _varRef   = _Ct(_Cc("var")  * _P"$" * _varName)
-- literal: any run of chars not starting @ or $
local _literal  = _C((1 - _S"@$")^1)

local _expr = _Ct((_procCall + _varRef + _literal)^0)

-- Parse a MudMaster expression string into a segment list.
-- Each segment is one of:
--   {type="str",  value="..."}                       literal text
--   {type="var",  name="varname"}                    $variable
--   {type="proc", name="Name", args={{segs},{segs}}} @proc() call
local function parseExpr(text)
    local raw = _expr:match(text) or {}
    local segments = {}
    for _, item in ipairs(raw) do
        if type(item) == "string" then
            table.insert(segments, {type="str", value=item})
        elseif item[1] == "proc" then
            -- item = {"proc", name, args_table}  (args_table is a list of raw arg strings)
            local argSegs = {}
            for _, rawArg in ipairs(item[3]) do
                local trimmed = rawArg:match("^%s*(.-)%s*$")
                if trimmed ~= "" then
                    table.insert(argSegs, parseExpr(trimmed))
                end
            end
            table.insert(segments, {type="proc", name=item[2], args=argSegs})
        elseif item[1] == "var" then
            table.insert(segments, {type="var", name=item[2]})
        end
    end
    return segments
end

-- Generate Lua code that evaluates to a string from a segment list.
-- Segments are joined with .. into a valid Lua string-concatenation expression.
local function codegenExpr(segments)
    local parts = {}
    for _, seg in ipairs(segments) do
        if seg.type == "str" then
            if seg.value ~= "" then
                table.insert(parts, string.format("%q", seg.value))
            end
        elseif seg.type == "var" then
            local key = tonumber(seg.name) and ("capture"..seg.name) or seg.name
            table.insert(parts, string.format("tostring(MMGlobals['%s'] or '')", key))
        elseif seg.type == "proc" then
            local argParts = {}
            for _, argSegs in ipairs(seg.args) do
                table.insert(argParts, codegenExpr(argSegs))
            end
            table.insert(parts, string.format("MMCompat.proc%s(%s)", seg.name, table.concat(argParts, ",")))
        end
    end
    if #parts == 0 then return '""' end
    return table.concat(parts, "..")
end

-- Generate a Lua expression fragment from a segment list (expression context).
-- Used for /if conditions: literal text stays verbatim (it's already Lua syntax,
-- e.g. " == ", " > 5"), $var → bare MMGlobals['name'], @proc() → MMCompat.procName().
-- Parts are concatenated as plain text — no Lua .. operator between them.
local function codegenExprCtx(segments)
    local parts = {}
    for _, seg in ipairs(segments) do
        if seg.type == "str" then
            table.insert(parts, seg.value)
        elseif seg.type == "var" then
            local key = tonumber(seg.name) and ("capture"..seg.name) or seg.name
            table.insert(parts, string.format("MMGlobals['%s']", key))
        elseif seg.type == "proc" then
            -- proc args are string-context values passed into the function
            local argParts = {}
            for _, argSegs in ipairs(seg.args) do
                table.insert(argParts, codegenExpr(argSegs))
            end
            table.insert(parts, string.format("MMCompat.proc%s(%s)", seg.name, table.concat(argParts, ",")))
        end
    end
    return table.concat(parts)
end

function MMScript:new(name, mmScript, indentLvl)
    local newObj = {}
    setmetatable(newObj, self)
    self.__index = self

    newObj.name = name
    newObj.script = mmScript
    newObj.pos = 1
    newObj.len = #mmScript
    newObj.indentLvl = indentLvl
    newObj.luaCode = {}
    newObj.cmdStack = {}

    -- table of which matches are being used for this script
    newObj.matchTbl = self.matchTbl or {}

    -- procedure replacement table, used to keep track of which procedures are used
    -- and local references are inserted at the top of the lua code to clean up the
    -- code a bit
    newObj.procTbl = self.procTbl or {}

    MMCompat.debug("indentLvl: " .. indentLvl)

    return newObj
end

function MMScript:debug(msg)
    if not MMCompat.isDebug then
        return
    end

    cecho(string.format("\n<white>[<orange>Dbg<white> <yellow>(%s:%s)<white>] %s\n",
        self.name, debug.getinfo(2).name or "unknown", msg))
end


function MMScript:getIndentLevel()
    return self.indentLvl
end


function MMScript:getIndentPadding()
    return string.rep("    ", self.indentLvl)
end


-- Helper function to skip whitespace characters
function MMScript:skipWhitespace()
    local i = self.pos
    while i <= self.len and self.script:sub(i, i):match("%s") do
        i = i + 1
    end
    self.pos = i
end


function MMScript:printScriptTableAtIndex()
    MMCompat.debug(self.script:sub(self.pos, self.len))
end


function MMScript:getCurrentChar()
    return self.script:sub(self.pos, self.pos)
end


function MMScript:pushCommand(cmdStr, indent)

    if indent then
        self.indentLvl = self.indentLvl + 1
    end

    local cmdTbl = {
        name = cmdStr,
        lvl = self.indentLvl,
        indent = indent
    }
    table.insert(self.cmdStack, cmdTbl)
end


function MMScript:insertLua(luaCodeStr)

    table.insert(self.luaCode, self:getIndentPadding() .. luaCodeStr)
    MMCompat.debug(string.format("insertLua (tab %d): %s",
            self.indentLvl, luaCodeStr))
    if MMCompat.isDebug then
        echo("\n")
        display(self.luaCode)
    end

end


function MMScript:popCommand()
    local cmdTbl = table.remove(self.cmdStack, #self.cmdStack)

    if not cmdTbl then
        MMCompat.error("No command to pop on the cmdStack")
        return
    end

    if cmdTbl.name == "if" or cmdTbl.name == "while" or cmdTbl.name == "for" then
        table.insert(self.lua)
        if cmdTbl.indent then
            if self.indentLvl > 1 then
                self.indentLvl = self.indentLvl - 1
            else
                MMCompat.error("Attempting to reduce indentLvl past 0")
            end
        end
    end
end


function MMScript:handleCommand()
    local command = {}
    local mark = self.pos

    --table.insert(command, self.script:sub(self.pos, self.pos))

    -- skip past the slash
    self.pos = self.pos + 1

    -- read command into 'command' until the next whitespace char
    while self.pos <= self.len and not self.script:sub(self.pos, self.pos):match("%s") do
        table.insert(command, self:getCurrentChar())
        self.pos = self.pos + 1
    end

    local cmdStr = table.concat(command)

    if cmdStr and cmdStr ~= "" then
        for k, v in pairs(MMCompat.functions) do
            -- if name matches a defined command and it has a conversion function
            if v.name == cmdStr and v.convert then

                -- convert() will extract arguments from the command and convert
                -- to lua code, placing the lua in self.luaCode and incrementing pos
                -- to the end of the converted mm script command
                local success, shouldIndent = v.convert(self)
                if success then
                    self:pushCommand(cmdStr, shouldIndent)
                end
            end
        end
    end

end


function MMScript:handleProcedure()
    -- Replace @ProcedureName(args) with MMCompat.procProcedureName(args), NO QUOTES

    MMCompat.debug("handleProcedure: ")
    self:printScriptTableAtIndex()

    self.pos = self.pos - 1

    local function strip_quotes_if_at(input)
        return input:gsub('"(.-)"', function(match)
            if match:find("@") then
                return match, true  -- Return without quotes if @ is found
            else
                return '"' .. match .. '"', false  -- Keep the string intact with quotes
            end
        end)
    end

    local text = self.script:sub(self.pos, self.len)

    local strippedText, wasStripped = strip_quotes_if_at(text)

    MMCompat.debug("strippedText: '" .. strippedText.."' len: " .. #text)

    self.pos = self.pos + #strippedText
    if wasStripped then
        self.pos = self.pos + 2
    end

    local processedCode, procLen, resultTbl = self:replaceProcedureCalls(strippedText)

    --[[
    if MMCompat.isDebug then
        MMCompat.debug("resultTbl:\n")
        display(resultTbl)
    end

    local codeStr = ""
    local prevType = ""
    for k, v in pairs(resultTbl) do
        if v.type == "proc" then
            if prevType == "str" then
                MMCompat.debug("type proc prevType str, appending '\"..'")
                codeStr = codeStr .. "\".."
            end

        elseif v.type == "str" then
            if prevType == "proc" then
                MMCompat.debug("type str prevType proc, appending '..\"'")
                codeStr = codeStr .. "..\""
            end

        end

        codeStr = codeStr .. v.value
        prevType = v.type
    end
    MMCompat.debug("handleProcedure codeStr: " .. codeStr)
    --]]

    MMCompat.debug("handleProcedure procLen: " .. procLen)
    MMCompat.debug("handleProcedure processedCode: " .. processedCode)

    self:insertLua(processedCode)
end


-- Finds the next statement in the mm code
-- increments pos ptr
function MMScript:findStatement()
    local ptrInc = self.pos
    local strResult = ""
    local buffer = {}

    -- Trim leading spaces and tabs
    while ptrInc <= self.len and (self.script:sub(ptrInc, ptrInc) == ' ' or self.script:sub(ptrInc, ptrInc) == '\t') do
        ptrInc = ptrInc + 1
    end

    if ptrInc > self.len then
        return false, "" -- Nothing to process
    end

    -- Define characters used for block start, end, escape, and procedure
    local chStartChar = '{'
    local chEndChar = '}'
    local chEscape = '\\'
    local procChar = '@'

    -- Determine if block delimiters are spaces
    local nBlockCount = 0
    if self.script:sub(ptrInc, ptrInc) ~= chStartChar then
        chEndChar = ' '
        chStartChar = ' '
        nBlockCount = 1 -- Start with a block already active
    end

    local nProcCount = 0
    local nPotentialProcCount = 0
    local ch1 = ""

    -- need to handle parentheses without them being a procedure
    -- as well as quotes for strings

    while ptrInc <= self.len do
        local ch = self.script:sub(ptrInc, ptrInc)
        ch1 = self.script:sub(ptrInc + 1, ptrInc + 1)
        --MMCompat.debug(string.format("findStatement ch '%s'  ch1 '%s'", ch, ch1))

        -- Handle escape sequences for procedure characters
        if ch == chEscape and ch1 == procChar then
            -- 1
            table.insert(buffer, chEscape)
            table.insert(buffer, procChar)
            ptrInc = ptrInc + 2
        elseif ch == procChar then
            -- 2
            -- Need to watch for procedures.  Each time we find a procedure
                -- we need to look for a matched set of parens.
            nPotentialProcCount = nPotentialProcCount + 1
            table.insert(buffer, ch)
            ptrInc = ptrInc + 1
        elseif ch == '(' and nPotentialProcCount > 0 then
            -- 3
            -- if we've seen an @ and now a ( it is a procedure
            nProcCount = nProcCount + 1
            nPotentialProcCount = nPotentialProcCount - 1
            table.insert(buffer, ch)
            ptrInc = ptrInc + 1
        elseif ch == chEscape and ch1 == ')' then
            -- 4
            -- If the user wants to print a closing paren while inside
            -- a procedure definition, they need to use the escape char.
            --table.insert(buffer, chEscape)
            table.insert(buffer, ')')
            --MMCompat.debug("findStatement (4) buffer: '"..buffer.."'")
            ptrInc = ptrInc + 2
        elseif ch == ')' and nProcCount > 0 then
            -- 5
            -- Decrement procedure count for closing parentheses
            nProcCount = nProcCount - 1
            table.insert(buffer, ch)
            --MMCompat.debug("findStatement (5) buffer: '"..buffer.."'")
            ptrInc = ptrInc + 1
        elseif ch == chEndChar and nProcCount == 0 then
            -- 6
            -- Handle block ending character
            nBlockCount = nBlockCount - 1
            if nBlockCount == 0 then
                ptrInc = ptrInc + 1 -- Move past the closing delimiter
                -- skip over a semicolon if it follows a block closing character
                if ptrInc <= self.len and self.script:sub(ptrInc, ptrInc) == ';' then
                    --MMCompat.debug("skipping semicolon after block close")
                    ptrInc = ptrInc + 1
                end
                break
            else
                table.insert(buffer, ch)
                ptrInc = ptrInc + 1
            end
        elseif ch == chStartChar and nBlockCount == 0 then
            -- 7
            -- If this is the first block symbol we need to skip over it, it should not
            -- be part of our result string.
            nBlockCount = nBlockCount + 1
            ptrInc = ptrInc + 1
        elseif ch == chStartChar and nProcCount == 0 then
            -- 8
            -- Nested blocks
            nBlockCount = nBlockCount + 1
            table.insert(buffer, ch)
            ptrInc = ptrInc + 1
        else
            -- 9
            -- Add the character to the buffer
            table.insert(buffer, ch)
            --MMCompat.debug("findStatement (9) inserting: '"..ch.."'")
            ptrInc = ptrInc + 1
        end
    end

    -- Handle mismatched parentheses
    if nProcCount > 0 then
        MMCompat.debug(string.format("Mismatched parens processing text:\nThis Line-->[%s]\n", strText))
    end

    -- Process the remaining text
    local remainingText = self.script:sub(ptrInc)
    strResult = table.concat(buffer)

    -- trim whitespace
    strResult = string.match(strResult, "^%s*(.-)%s*$")

    -- remove ending semicolon
    if string.sub(strResult, -1) == ";" then
        strResult = strResult:sub(1, -2)
    end

    self.pos = ptrInc

    MMCompat.debug("findStatement returning: '"..strResult.."'")
    --MMCompat.debug("findStatement remaining: '"..remainingText.."'")

    return true, strResult, remainingText
end


function MMScript:handleAlias()
    -- read until a closing brace?
    self:skipWhitespace()
    local mark = self.pos
    local aliasNameTbl = {}
    local aliasName = ""
    local doingArg = false
    local argTbl = {}

    MMCompat.debug("handleAlias")

    while self.pos <= self.len do
        local char = self:getCurrentChar()

        if char == " " then
            if not doingArg then
                doingArg = true
                aliasName = table.concat(aliasNameTbl)
                MMCompat.debug("handleAlias found aliasName: " .. aliasName)
                --self:skipWhitespace()
            else
                if #argTbl > 0 then
                    -- only insert spaces if we've already started adding to the argument
                    table.insert(argTbl, char)
                end
            end
        else
            if char == ";" or char == "}" or char == "\n" then
                if doingArg then
                    MMCompat.debug("found " .. char .. " in alias arg, breaking loop")
                else
                    MMCompat.debug("found " .. char .. " in alias name, breaking loop")
                    aliasName = table.concat(aliasNameTbl)
                    MMCompat.debug("handleAlias found aliasName: " .. aliasName)
                    argTbl = nil
                end
                break
            else
                if doingArg then
                    table.insert(argTbl, char)
                else
                    table.insert(aliasNameTbl, char)
                end
            end
    
        end

        self.pos = self.pos + 1
    end

    -- assemble the alias name if we're done parsing and dont have a name yet
    if aliasName == "" and not doingArg then
        aliasName = table.concat(aliasNameTbl)
    end

    local argStr = ""
    if argTbl then
        argStr = table.concat(argTbl)
        argStr = self:replaceProcedureCalls(argStr)
        MMCompat.debug("alias arg: " .. argStr)
    end

    MMCompat.debug("handleAlias, name: '" .. aliasName .. "', arg: '" .. (doingArg and argStr or "") .. "'")

    local aliasExp = string.format("expandAlias(\"%s%s\"%s)",
        aliasName, (doingArg and " " or ""), (doingArg and (".."..argStr) or ""))

    self:insertLua(aliasExp)

    -- TODO turn this into a lua function call
    --self:insertLua(string.format("expandAlias(\"%s \"..%s)",
    --    aliasName, argStr))
end


function MMScript:handleVariable()
    local mark = self.pos
    local varName = {}

    while self.pos <= self.len do
        local char = self:getCurrentChar()

        if char == " " then

            local varNameStr = table.concat(varName)

            MMCompat.debug("handleVariable found: " .. varNameStr)

            -- we've hit the end of the alias arg
            self:insertLua(string.format("MMGlobals['%s']",
                varNameStr))

            return true
        else
            table.insert(varName, char)
        end

        self.pos = self.pos + 1
    end
end


-- Function to replace $variables in the string with the actual value
-- of MMGlobals[variableName]
function MMScript:replaceVariables(str, encapsulate)

    -- Find all $variables and replace them in one pass
    for var_name in string.gmatch(str, "%$[%w_]+") do
        local key = var_name:sub(2)  -- Remove the $ symbol
        local keyNum = tonumber(key)
        if keyNum then
            key = "capture"..key
        end

        --local value = globals_table[key] or var_name  -- Lookup the value in globals_table or keep the original
        local valueStr = ""
        if encapsulate then
            valueStr = "\"..MMGlobals['"..key.."']..\""
        else
            valueStr = "MMGlobals['"..key.."']"
        end

        if not table.index_of(self.matchTbl, valueStr) then
            table.insert(self.matchTbl, valueStr)
        end

        str = string.gsub(str, var_name, valueStr)

        if MMCompat.isDebug then
            echo("\nvar_name: " .. var_name .. "\n")
            echo("key: " .. key .. "\n")
            echo("replaced: " .. str .. "\n")
        end

        MMGlobals[key] = MMGlobals[key] or ""

        local varTbl, idx = MMCompat.findVariableByNameOrId(key)
        if not varTbl then
            local varTbl = {
                name = key,
                group = ""
            }
            table.insert(MMCompat.save.variables, varTbl)
            MMCompat.saveData()
        end
    end

    if MMCompat.isDebug then
        self:debug("matchTbl:\n")
        display(self.matchTbl)
    end

    return str
end


function MMScript:replaceProcedureCalls(text)
    self:debug("'" .. text .. "'")

    local segments = parseExpr(text)

    -- side effects: register variables in MMGlobals/save, register proc shortcuts
    local function walk(segs)
        for _, seg in ipairs(segs) do
            if seg.type == "var" then
                local key = tonumber(seg.name) and ("capture"..seg.name) or seg.name
                MMGlobals[key] = MMGlobals[key] or ""
                local varTbl = MMCompat.findVariableByNameOrId(key)
                if not varTbl then
                    table.insert(MMCompat.save.variables, {name=key, group=""})
                    MMCompat.saveData()
                end
            elseif seg.type == "proc" then
                local fullName = "MMCompat.proc"..seg.name
                local found = false
                for _, v in pairs(self.procTbl) do
                    if v.proc == fullName then found = true; break end
                end
                if not found then
                    table.insert(self.procTbl, {proc=fullName, repl=seg.name})
                end
                for _, argSegs in ipairs(seg.args) do
                    walk(argSegs)
                end
            end
        end
    end
    walk(segments)

    local code = codegenExpr(segments)
    self:debug("-> " .. code)
    return code, #segments, nil
end


-- Deprecated: replaceProcedureCalls now returns fully formed codegen output directly.
-- This stub exists only for call sites not yet updated.
function MMScript:sanitizeStringArg(tbl)
    return tbl or ""
end


-- Parse and codegen a MudMaster expression for use in an /if condition or other
-- Lua expression context.  Unlike replaceProcedureCalls, literal text is kept
-- verbatim (not quoted), so operators like ==, >, and, or stay as Lua code.
-- $var → MMGlobals['var']  (bare reference)
-- @proc() → MMCompat.procName(...)
function MMScript:replaceExpression(text)
    self:debug("replaceExpression: '" .. text .. "'")
    local segments = parseExpr(text)

    -- same side-effects as replaceProcedureCalls: register vars and procs
    local function walk(segs)
        for _, seg in ipairs(segs) do
            if seg.type == "var" then
                local key = tonumber(seg.name) and ("capture"..seg.name) or seg.name
                MMGlobals[key] = MMGlobals[key] or ""
                local varTbl = MMCompat.findVariableByNameOrId(key)
                if not varTbl then
                    table.insert(MMCompat.save.variables, {name=key, group=""})
                    MMCompat.saveData()
                end
            elseif seg.type == "proc" then
                local fullName = "MMCompat.proc"..seg.name
                local found = false
                for _, v in pairs(self.procTbl) do
                    if v.proc == fullName then found = true; break end
                end
                if not found then
                    table.insert(self.procTbl, {proc=fullName, repl=seg.name})
                end
                for _, argSegs in ipairs(seg.args) do
                    walk(argSegs)
                end
            end
        end
    end
    walk(segments)

    local code = codegenExprCtx(segments)
    self:debug("replaceExpression -> '" .. code .. "'")
    return code
end


function MMScript:getProcReplacementCode()
    local codeTbl = {}

    if #self.procTbl > 0 then
        for k, v in pairs(self.procTbl) do
            table.insert(codeTbl, string.format("local %s = %s", v.repl, v.proc))
        end
    end

    return table.concat(codeTbl, "\n") .. "\n"
end


function MMScript:convertMMToLua()
    self:debug(string.format("script: <<%s>>", self.script))

    local buffer = {}

    -- Main loop to parse the script character by character
    --[[
    while self.pos <= self.len do
        self:skipWhitespace()

        local char1 = self:getCurrentChar()

        MMCompat.debug("convertMMToLua: char1: " .. char1)

        local newPos = self.pos

        if char1 == "/" then
            self:handleCommand()
        elseif char1 == "@" then
            self:handleProcedure()
            buffer = {}
        --elseif char1 == "$" then
        --    self:handleVariable()
        elseif char1 == " " or char1 == ";" then
            local bufferStr = table.concat(buffer)

            if bufferStr and #bufferStr > 0 then
                -- check if we've read an alias
                --local aliasTbl = MMCompat.findAliasByNameOrId(bufferStr)
                --if aliasTbl then
                    local aliasHandled = self:handleAlias(bufferStr)
                    if aliasHandled then
                        buffer = {}
                    end
                --end
            --else
                -- no alias found, not sure what to do yet
                --table.insert(buffer, char1)
            end
        else
            table.insert(buffer, char1)
        end

        self.pos = self.pos + 1
    end
    ]]

    while self.pos <= self.len do
        self:skipWhitespace()

        local char1 = self:getCurrentChar()

        if not char1 or char1 == "" then
            break
        end

        self:debug("char1: '" .. char1 .. "'")

        local newPos = self.pos

        if char1 == "/" then
            self:handleCommand()
        elseif char1 == "@" then
            self:handleProcedure()
            buffer = {}
        --elseif char1 == "$" then
        --    self:handleVariable()
        elseif char1 == " " or char1 == "\n" then
            -- skip it, but this should be covered by skipWhitespace...
            self:debug("skipping space")
        else
            self:handleAlias()
            --table.insert(buffer, char1)
        end

        self.pos = self.pos + 1
    end

    --[=[
    local bufferStr = table.concat(buffer)

    if bufferStr and #bufferStr > 0 then
        MMCompat.debug("convertMMToLua buffer: " .. bufferStr)

        if not string.find(bufferStr, '"') then
            bufferStr = "[["..bufferStr.."]]"
        end

        self:insertLua(bufferStr)
    end
    ]=]

    -- Return the generated Lua code as a single string
    return table.concat(self.luaCode, "\n"), self.luaCode
end