local PLUGIN = PLUGIN

ENT.Type = "anim"
ENT.PrintName = "Container"
ENT.Category = "Helix"
ENT.Spawnable = false
ENT.bNoPersist = true

function ENT:SetupDataTables()
	self:NetworkVar("Int", 0, "ID")
	self:NetworkVar("Bool", 0, "Locked")
	self:NetworkVar("String", 0, "DisplayName")

	if (SERVER) then
		-- A dupe can supply a name, but the inventory and lock belong to this container.
		self.RestoreNetworkVars = function(entity, data)
			if (istable(data) and isstring(data.DisplayName)) then
				entity:SetDisplayName(data.DisplayName)
			end
		end
	end
end

if (SERVER) then
	local function CopyItemData(item, data)
		local copy = istable(data) and table.Copy(data) or {}
		local isBag = item.isBag or item.base == "base_bags" or copy.isBag

		if (isBag) then
			copy.id = nil
		end

		return copy, isBag
	end

	function ENT:Initialize()
		self:PhysicsInit(SOLID_VPHYSICS)
		self:SetSolid(SOLID_VPHYSICS)
		self:SetUseType(SIMPLE_USE)
		self.receivers = {}

		local definition = ix.container.stored[self:GetModel():lower()]

		if (definition) then
			self:SetDisplayName(definition.name)
		end

		local physObj = self:GetPhysicsObject()

		if (IsValid(physObj)) then
			physObj:EnableMotion(true)
			physObj:Wake()
		end
	end

	function ENT:SetInventory(inventory)
		if (inventory) then
			self:SetID(inventory:GetID())
		end
	end

	function ENT:CreateInventory(items)
		local model = self:GetModel():lower()

		if (!ix.container.stored[model] or self.ixInventoryPending or self:GetInventory()) then return end

		self.ixInventoryPending = true

		ix.inventory.New(0, "container:" .. model, function(inventory)
			inventory.vars.isBag = true
			inventory.vars.isContainer = true

			-- Keep the container closed until every item has been placed, including with synchronous SQLite callbacks.
			local pending = 1

			local function FinishItem()
				pending = pending - 1

				if (pending > 0) then return end

				if (!IsValid(self)) then
					for _, item in pairs(inventory:GetItems(true)) do
						item:Remove()
					end

					local index = inventory:GetID()
					ix.item.inventories[index] = nil
					local query = mysql:Delete("ix_inventories")
						query:Where("inventory_id", index)
						query:Execute()

					return
				end

				self.ixInventoryPending = nil
				self:SetInventory(inventory)
				PLUGIN:SaveContainer()
			end

			if (IsValid(self) and istable(items)) then
				for _, entry in ipairs(items) do
					if (!istable(entry) or !isstring(entry.uniqueID) or !isnumber(entry.x) or !isnumber(entry.y)) then continue end

					local uniqueID = ix.item.ResolveLegacyID(entry.uniqueID)
					local item = ix.item.list[uniqueID]

					if (!item) then continue end

					local data, isBag = CopyItemData(item, entry.data)
					pending = pending + 1

					if (!inventory:Add(uniqueID, 1, data, entry.x, entry.y, true, FinishItem, !isBag)) then
						FinishItem()
					end
				end
			end

			FinishItem()
		end)
	end

	function ENT:OnEntityCopyTableFinish(data)
		if (data.DT) then
			data.DT.ID = nil
			data.DT.Locked = nil
		end

		local inventory = self:GetInventory()
		if (!inventory) then return end

		local items = {}
		for _, item in SortedPairs(inventory:GetItems(true)) do
			items[#items + 1] = {
				uniqueID = item.uniqueID,
				x = item.gridX,
				y = item.gridY,
				data = CopyItemData(item, item.data)
			}
		end

		data.ixContainerItems = items
	end

	function ENT:OnDuplicated(data)
		self:CreateInventory(data.ixContainerItems)
	end

	if (ix.currencyEnabled) then
		function ENT:SetMoney(amount)
			self.money = math.max(0, math.Round(tonumber(amount) or 0))
		end

		function ENT:GetMoney()
			return self.money or 0
		end
	end

	function ENT:OnRemove()
		local index = self:GetID()

		if (!ix.shuttingDown and !self.ixIsSafe and ix.entityDataLoaded and index > 0) then
			local inventory = ix.item.inventories[index]

			if (inventory) then
				ix.item.inventories[index] = nil

				local query = mysql:Delete("ix_items")
					query:Where("inventory_id", index)
				query:Execute()

				query = mysql:Delete("ix_inventories")
					query:Where("inventory_id", index)
				query:Execute()

				hook.Run("ContainerRemoved", self, inventory)
			end
		end
	end

	function ENT:OpenInventory(activator)
		local inventory = self:GetInventory()

		if (inventory) then
			local name = self:GetDisplayName()
			local definition = ix.container.stored[self:GetModel():lower()]

			ix.storage.Open(activator, inventory, {
				name = name,
				entity = self,
				searchTime = ix.config.Get("containerOpenTime", 0.7),
				OnPlayerOpen = function()
					if (definition.OnOpen) then
					    definition.OnOpen(self, activator)
					end
				end,
				OnPlayerClose = function()
					if (definition.OnClose) then
						definition.OnClose(self, activator)
					end

					ix.log.Add(activator, "closeContainer", name, inventory:GetID())
				end
			})

			if (self:GetLocked()) then
				self.Sessions[activator:GetCharacter():GetID()] = true
			end

			ix.log.Add(activator, "openContainer", name, inventory:GetID())
		end
	end

	function ENT:Use(activator)
		local inventory = self:GetInventory()

		if (inventory and (activator.ixNextOpen or 0) < CurTime()) then
			local character = activator:GetCharacter()

			if (character) then
				local definition = ix.container.stored[self:GetModel():lower()]

				if (self:GetLocked() and !self.Sessions[character:GetID()]) then
					self:EmitSound(definition.locksound or "doors/default_locked.wav")

					if (!self.keypad) then
						net.Start("ixContainerPassword")
							net.WriteEntity(self)
						net.Send(activator)
					end
				else
					self:OpenInventory(activator)
				end
			end

			activator.ixNextOpen = CurTime() + 1
		end
	end
else
	ENT.PopulateEntityInfo = true

	local COLOR_LOCKED = Color(200, 38, 19, 200)
	local COLOR_UNLOCKED = Color(135, 211, 124, 200)

	function ENT:OnPopulateEntityInfo(tooltip)
		local definition = ix.container.stored[self:GetModel():lower()]
		local bLocked = self:GetLocked()

		surface.SetFont("ixIconsSmall")

		local iconText = bLocked and "P" or "Q"
		local iconWidth, iconHeight = surface.GetTextSize(iconText)

		-- minimal tooltips have centered text so we'll draw the icon above the name instead
		if (tooltip:IsMinimal()) then
			local icon = tooltip:AddRow("icon")
			icon:SetFont("ixIconsSmall")
			icon:SetTextColor(bLocked and COLOR_LOCKED or COLOR_UNLOCKED)
			icon:SetText(iconText)
			icon:SizeToContents()
		end

		local title = tooltip:AddRow("name")
		title:SetImportant()
		title:SetText(self:GetDisplayName())
		title:SetBackgroundColor(ix.config.Get("color"))
		title:SetTextInset(iconWidth + 8, 0)
		title:SizeToContents()

		if (!tooltip:IsMinimal()) then
			title.Paint = function(panel, width, height)
				panel:PaintBackground(width, height)

				surface.SetFont("ixIconsSmall")
				surface.SetTextColor(bLocked and COLOR_LOCKED or COLOR_UNLOCKED)
				surface.SetTextPos(4, height * 0.5 - iconHeight * 0.5)
				surface.DrawText(iconText)
			end
		end

		local description = tooltip:AddRow("description")
		description:SetText(definition.description)
		description:SizeToContents()
	end
end

function ENT:GetInventory()
	local index = self:GetID()

	if (index > 0) then
		return ix.item.inventories[index]
	end
end
