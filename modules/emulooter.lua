-- Emulooter Integration Module
local mq              = require('mq')
local Base            = require("modules.base")
local Combat          = require("utils.combat")
local Comms           = require("utils.comms")
local Config          = require('utils.config')
local Core            = require("utils.core")
local Events          = require("utils.events")
local Globals         = require('utils.globals')
local Logger          = require("utils.logger")
local Modules         = require("utils.modules")
local Ui              = require('utils.ui')

local suppressWarning = true

local Module          = { _version = '1.0', _name = "Emulooter", _author = 'Algar', }
Module.__index        = Module
setmetatable(Module, { __index = Base, })
Module.CommandHandlers = {}

Module.TempSettings    = {}

Module.FAQ             = {
    {
        Question = "How do I use Emulooter with RGMercs?",
        Answer = "Choose Emulooter as the Loot Module Type and turn on Load Emulooter. RGMercs then tells it when each character may loot, and waits while it does.\n\n" ..
            "Looting stops for a fight, a needed heal, a mez or a charm. Looting Timeout is how long it may go on before RGMercs takes another turn.\n\n" ..
            "Rules, chests, vendors and the bank are handled in Emulooter: type /el to open it, or /el help for a list of commands.",
        Settings_Used = "UseEmulooter",
    },
}

Module.DefaultConfig   = {
    ['UseEmulooter']                           = {
        DisplayName = "Load Emulooter",
        Group = "General",
        Header = "Loot(Emu)",
        Category = "Emulooter",
        Index = 1,
        Tooltip = "Load Emulooter in directed mode. Turning this off will unload the looting script.",
        Default = false,
        OnChange = function()
            Modules:RequestLootModuleSync()
        end,
    },
    ['EmulooterCombatLooting']                 = {
        DisplayName = "Combat Looting",
        Group = "General",
        Header = "Loot(Emu)",
        Category = "Emulooter",
        Index = 2,
        Tooltip = "Enables looting during RGMercs-defined combat.",
        Default = false,
    },
    ['EmulooterLootDelay']                     = {
        DisplayName = "Loot Delay",
        Group = "General",
        Header = "Loot(Emu)",
        Category = "Emulooter",
        Index = 3,
        Tooltip = "The length of time in seconds we will wait after combat ends before looting.",
        Default = 2,
        Min = 0,
        Max = 30,
        Warning = function()
            if not Config:GetSetting('UseEmulooter') or Config:GetSetting('EmulooterCombatLooting') then return false, "" end
            if Config:GetSetting('DoPull') and Config:GetSetting('PullDelay') <= Config:GetSetting('EmulooterLootDelay') then
                return true, "Warning: Pull Delay is at or below Loot Delay - pulling will resume before looting begins."
            end
            return false, ""
        end,
    },
    ['EmulooterRespectMedState']               = {
        DisplayName = "Respect Med State",
        Group = "General",
        Header = "Loot(Emu)",
        Category = "Emulooter",
        Index = 4,
        Tooltip = "Hold looting if you are currently meditating.",
        Default = false,
    },
    ['EmulooterLootingTimeout']                = {
        DisplayName = "Looting Timeout",
        Group = "General",
        Header = "Loot(Emu)",
        Category = "Emulooter",
        Index = 5,
        Tooltip = "The length of time in seconds that RGMercs will allow Emulooter to loot in a single check.",
        Default = 5,
        Min = 1,
        Max = 30,
    },
    ['EmulooterMaxChaseDistance']              = {
        DisplayName = "Max Chase Targ Dist",
        Group = "General",
        Header = "Loot(Emu)",
        Category = "Emulooter",
        Index = 6,
        Tooltip = "If chase is on, we won't loot (and will abort looting) any corpses when the chase target is farther than this value away from us.",
        Default = 300,
        Min = 1,
        Max = 20000,
    },
    ['EmulooterBreakInvis']                    = {
        DisplayName = "Break Invis for Looting",
        Group = "General",
        Header = "Loot(Emu)",
        Category = "Emulooter",
        Index = 7,
        Tooltip = "Enables looting if hidden or invisible.",
        Default = false,
    },
    [string.format("%s_Popped", Module._name)] = {
        DisplayName = Module._name .. " Popped",
        Type = "Custom",
        Default = false,
    },
}

function Module:New()
    return Base.New(self)
end

function Module:Init()
    Base.Init(self)
    self:LootMessageHandler()
    if not Core.OnEMU() then
        Logger.log_debug("\ay[LOOT]: \agWe are not on EMU unloading module. Build: %s", Globals.BuildType)
    else
        self:SyncLootScript()
        Logger.log_debug("\ay[LOOT]: \agEmulooter module loaded.")
    end

    return { self = self, defaults = self.DefaultConfig, }
end

function Module:ShouldRender()
    return Core.OnEMU()
end

function Module:Render()
    Base.Render(self)
    local useEmulooter = Config:GetSetting('UseEmulooter')
    Ui.RenderColoredText(useEmulooter and Globals.Constants.BasicColors.Green or Globals.Constants.BasicColors.LightRed, "Directed Emulooter looting is %s.",
        useEmulooter and "ENABLED" or "DISABLED")
    ImGui.Text(
        "Directed control of the Emulooter script for looting on emu servers.\nSee the Loot category in the General options for integration settings.\nType /el to open Emulooter for all else.")
end

--- Waits while Emulooter works, until it is done or something more important comes up.
function Module:DoLooting()
    local maxWait = Config:GetSetting('EmulooterLootingTimeout') * 1000
    while self.TempSettings.Looting do
        if mq.TLO.Lua.Script('emulooter').Status() ~= 'RUNNING' then
            self:ClearLooting()
            break
        end

        if Combat.GetCombatState() == "Combat" and not Config:GetSetting('EmulooterCombatLooting') then
            self:AbortLooting("combat")
            break
        end

        if not Core.CombatActionsCheck() then
            self:AbortLooting("a charm, mez, heal or reposition")
            break
        end

        -- A trip to a vendor or the bank is meant to leave the group, and takes as long as it takes
        if not self.TempSettings.InTown then
            if not self:CheckChaseTargetInRange() then
                self:AbortLooting("chase target distance")
                break
            end

            if maxWait <= 0 then
                self:AbortLooting("timeout")
                break
            end
        end

        mq.delay(20, function() return not self.TempSettings.Looting end)
        maxWait = maxWait - 20
        mq.doevents()
        Events.DoEvents()
    end
    Logger.log_verbose("\ay[LOOT]: \atFinished or Aborted Looting: \agResuming")
end

--- Stops Emulooter and closes the corpse, but leaves a trip to town running.
---@param reason string What came up
function Module:AbortLooting(reason)
    Logger.log_debug("\ay[LOOT]: Aborting Actions due to %s!", reason)
    if self.TempSettings.InTown then return end

    self:SendTurn('stop', reason)
    -- An item on its way to the bags gets there first
    mq.delay(1000, function() return not self.TempSettings.Looting end)
    if mq.TLO.Window('LootWnd').Open() then mq.TLO.Window('LootWnd').DoClose() end
    self.TempSettings.Looting = false
end

--- Tells Emulooter to loot or to stop.
---@param subject string may or stop
---@param reason string|nil Why to stop
function Module:SendTurn(subject, reason)
    self.TempSettings.Turn = (self.TempSettings.Turn or 0) + 1
    self.Actor:send({ mailbox = 'emulooter', script = 'emulooter', server = Globals.CurServer, character = Globals.CurLoadedChar, }, {
        Subject = subject,
        Server = Globals.CurServer,
        Bot = Comms.ScriptName,
        Script = 'rgmercs',
        Mailbox = 'emulooter_module',
        Turn = self.TempSettings.Turn,
        Why = reason,
        InCombat = Config:GetSetting('EmulooterCombatLooting'),
        WhileInvis = Config:GetSetting('EmulooterBreakInvis'),
    })
end

--- Takes in when Emulooter starts and finishes.
function Module:LootMessageHandler()
    self.Actor = self:RegisterActor('emulooter_module', function(message)
        local mail = message()
        if mail.Server ~= Globals.CurServer or mail.Who ~= Globals.CurLoadedChar then return end

        self.TempSettings.Answered = true
        self.TempSettings.HasWork = mail.Work == true
        if mail.Subject == 'busy' then
            if mail.Town then
                self.TempSettings.InTown = true
                self.TempSettings.Looting = true
            elseif mail.Turn == self.TempSettings.Turn then
                self.TempSettings.FoundWork = true
            end
        elseif mail.Subject == 'idle' and (self.TempSettings.InTown or mail.Turn == self.TempSettings.Turn) then
            self.TempSettings.InTown = false
            self.TempSettings.Looting = false
        end
    end)
end

--- Forgets what Emulooter was doing.
function Module:ClearLooting()
    self.TempSettings.Looting = false
    self.TempSettings.InTown = false
    self.TempSettings.Answered = false
    self.TempSettings.HasWork = false
end

function Module:Shutdown()
    Logger.log_debug("\ay[LOOT]: \axEmulooter Integration Module Unloaded.")
    self:StopLootScript()
end

--- Ends the copy of Emulooter we direct.
function Module:StopLootScript()
    if self.TempSettings.DirectingEmulooter and mq.TLO.Lua.Script('emulooter').Status() == 'RUNNING' then
        Core.DoCmd("/el quit")
    end
    self.TempSettings.DirectingEmulooter = false
    self.TempSettings.StartedEmulooter = false
    self:ClearLooting()
end

--- Starts Emulooter in directed mode when UseEmulooter is on and it isn't running, or ends the copy we direct when it is off.
function Module:SyncLootScript()
    if not Core.OnEMU() then return end

    if not Config:GetSetting('UseEmulooter') then
        self:StopLootScript()
        return
    end

    if mq.TLO.Lua.Script('emulooter').Status() ~= 'RUNNING' then
        Core.DoCmd("/lua run emulooter directed rgmercs")
        self.TempSettings.StartedEmulooter = true
        suppressWarning = true
    end
    self.TempSettings.DirectingEmulooter = true
end

--- Checks that the chase target is near enough to loot.
---@return boolean
function Module:CheckChaseTargetInRange()
    if Config:GetSetting('ChaseOn') then
        local chaseSpawn = mq.TLO.Spawn("pc =" .. Core.GetChaseTarget())
        if chaseSpawn() and chaseSpawn.ID() > 0 and (chaseSpawn.Distance3D() or 0) > Config:GetSetting('EmulooterMaxChaseDistance') then
            return false
        end
    end
    return true
end

function Module:GiveTime()
    if not Config:GetSetting('UseEmulooter') then return end

    if Globals.PauseMain or Modules.LootModuleSyncPending then return end
    if mq.TLO.Lua.Script('emulooter').Status() ~= 'RUNNING' then
        self:ClearLooting()
        if not self.TempSettings.StartedEmulooter then
            -- It was still ending from the last time when we looked
            self:SyncLootScript()
        elseif not suppressWarning then
            Logger.log_error("\ar[LOOT]: Looting is enabled, but Emulooter does not appear to be running!")
            Comms.PrintGroupMessage("%s has looting enabled, but Emulooter does not appear to be running!", mq.TLO.Me.CleanName())
            suppressWarning = true
        end
        return
    end

    suppressWarning = false

    -- A copy that was just started hasn't heard from us
    local scriptId = mq.TLO.Lua.Script('emulooter').PID()
    if scriptId ~= self.TempSettings.ScriptId then
        self:ClearLooting()
        self.TempSettings.ScriptId = scriptId
    end

    if self.TempSettings.Looting then
        self:DoLooting()
        return
    end

    if Globals.GetTimeMS() < (self.TempSettings.NextAsk or 0) then return end

    -- Emulooter does nothing until it hears from us, and only tells us about a trip to town once it has
    if not self.TempSettings.Answered then
        self.TempSettings.NextAsk = Globals.GetTimeMS() + 500
        self:SendTurn('stop')
        return
    end

    if not self.TempSettings.HasWork then return end

    if (not Config:GetSetting('EmulooterBreakInvis') and mq.TLO.Me.Invis()) or mq.TLO.Me.Feigning() then return end

    if Combat.CombatNavActive() then return end

    if not self:CheckChaseTargetInRange() then
        Logger.log_super_verbose("\ay::LOOT:: \arAborted!\ax Chase Target too far away.")
        return
    end

    if Config:GetSetting('EmulooterRespectMedState') and Globals.InMedState then
        Logger.log_super_verbose("\ay::LOOT:: \arAborted!\ax Meditating.")
        return
    end

    if not Config:GetSetting('EmulooterCombatLooting') then
        if Combat.GetCachedCombatState() == "Combat" then return end
        if not Combat.CombatSettled(Config:GetSetting('EmulooterLootDelay') * 1000) then
            Logger.log_super_verbose("\ay::LOOT:: \arHolding!\ax Waiting for combat to settle before looting.")
            return
        end
    end

    if not Core.CombatActionsCheck() then return end

    Logger.log_verbose("\ay[LOOT]: \aoPausing for \atLoot Actions")
    self.TempSettings.FoundWork = false
    self.TempSettings.Looting = true
    self:SendTurn('may')
    self:DoLooting()
    if not self.TempSettings.FoundWork then self.TempSettings.NextAsk = Globals.GetTimeMS() + 500 end
end

return Module
