--!strict
--!optimize 2
--!native
-- Luau 0.749 experimental class lowering and class-visitor pass.
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local Arena = require("./Arena")
local BytecodeBuilder = require("./BytecodeBuilder")
local BytecodeDefs = require("./BytecodeDefs")
local CompilerBuiltins = require("./CompilerBuiltins")
local CompilerExpr = require("./CompilerExpr")

local K, OP = Arena.Kinds, BytecodeDefs.Opcodes
local kInvalidReg, kDefaultAllocPc, kMaxClassNest = 255, 0xffffffff, 256
local CONST_LIM = "Exceeded constant limit; simplify the code to compile"
type Ctx = CompilerExpr.CompilerCtx
local D: any = nil
local function bind(deps: any)
	D = deps
end
local function getClassNodeName(ctx: Ctx, decl: any): string
	if decl.declModifier ~= "None" then
		return ctx.symbols[ctx.bindings[decl.localName].name]
	end
	local k = ctx.kinds[decl.exprName]
	if k == K.AstExprLocal then
		return ctx.symbols[ctx.bindings[ctx.nodes[decl.exprName]["local"]].name]
	elseif k == K.AstExprGlobal then
		return ctx.symbols[ctx.nodes[decl.exprName].name]
	elseif k == K.AstExprError then
		return "*error*"
	end
	error("Unreachable class name")
end
local function computePrivateFieldInfo(ctx: Ctx, sym: number, s: number, f: number): (number, number, boolean)
	local cc = ctx.currClasses
	assert(cc and #cc > 0, "expected enclosing classes")
	for i = #cc, 1, -1 do
		local off = ctx.classPrivateFieldOffsets[cc[i]]
		if off and off[sym] then
			return off[sym].offset, i - 1, off[sym].isStatic
		end
	end
	D.raiseCompileError(ctx, s, f, "Attempt to access undefined private field")
	return 0, 0, false
end
local function compilePrivateFieldAccess(ctx: Ctx, expr: any, target: number, source: number, nc: boolean?)
	local off, nest, isStat = computePrivateFieldInfo(ctx, expr.index, expr.start, expr.finish)
	ctx.bytecode:emitABC(OP.LOP_GETPRIVATEFIELD, target, source, nest)
	ctx.bytecode:emitAux(bit32.bor(if nc then 512 else 0, if isStat then 256 else 0, off))
end
local function addStrOrErr(ctx: Ctx, str: string, s: number, f: number): number
	local cid = ctx.bytecode:addConstantString(str)
	if cid < 0 then
		D.raiseCompileError(ctx, s, f, CONST_LIM)
	end
	return cid
end

local function compileClassObject(ctx: Ctx, declId: number, dest: number)
	assert(ctx.flagDebugClasses, "classes flag must be enabled")
	local decl, oldTop, bc, sreg = ctx.nodes[declId], ctx.regTop, ctx.bytecode, kInvalidReg
	if decl.super ~= 0 then
		sreg = D.getExprLocalReg(ctx, decl.super)
		if sreg < 0 then
			sreg = D.allocReg(ctx, declId, 1)
			CompilerExpr.compileExpr(ctx, decl.super, sreg)
		end
	end
	bc:emitABC(OP.LOP_NEWCLASS, dest, sreg, if decl.open then 1 else 0)
	local auxOff = bc:emitLabel()
	bc:emitAux(0xDEADBEEF)
	local isNone = decl.declModifier == "None"
	local sOff = if isNone then ctx.starts[decl.exprName] else ctx.bindings[decl.localName].start
	local fOff = if isNone then ctx.finishes[decl.exprName] else ctx.bindings[decl.localName].finish
	local nameCid = addStrOrErr(ctx, getClassNodeName(ctx, decl), sOff, fOff)
	local nPInst, nPStat, hasCtor, temp = 0, 0, false, D.allocReg(ctx, declId, 1)
	local shape: BytecodeBuilder.ClassShape = {
		className = nameCid,
		numPrivateInstanceProps = 0,
		numPrivateStaticProps = 0,
		propertyNames = {},
		methodNames = {},
	}
	if decl.members ~= 0 then
		local f = ctx.listFirsts[decl.members]
		for i = f, f + ctx.listCounts[decl.members] - 1 do
			local mid = ctx.listValues[i]
			local mk, m = ctx.kinds[mid], ctx.nodes[mid]
			if mk == K.AstClassProperty then
				if m.access == "Private" then
					if nPInst >= 256 then
						D.raiseCompileError(ctx, m.start, m.finish, "Exceeded private property limit")
					end
					nPInst += 1
				else
					table.insert(shape.propertyNames, addStrOrErr(ctx, ctx.symbols[m.name], m.nameStart, m.nameFinish))
				end
			elseif mk == K.AstClassMethod then
				CompilerExpr.compileExprFunction(ctx, m["function"], temp, dest)
				local mname = ctx.symbols[m.functionName]
				if m.access == "Private" then
					if nPStat >= 256 then
						D.raiseCompileError(ctx, m.start, m.finish, "Exceeded private method limit")
					end
					bc:emitABC(OP.LOP_NEWCLASSMEMBER, dest, 1, temp)
					bc:emitAux(nPStat)
					nPStat += 1
				else
					local cid = bc:addConstantString(mname)
					D.checkConstantNode(ctx, cid, m["function"])
					table.insert(shape.methodNames, cid)
					bc:emitABC(OP.LOP_NEWCLASSMEMBER, dest, 0, temp)
					bc:emitAux(cid)
				end
				if mname == "__init" then
					if m.access ~= "Public" then
						D.raiseCompileError(ctx, m.start, m.finish, "private constructor is unsupported")
					end
					hasCtor = true
				end
			end
		end
	end
	shape.numPrivateInstanceProps, shape.numPrivateStaticProps = nPInst, nPStat
	if not hasCtor then
		local initCid = bc:addConstantString("__init")
		D.checkConstantNode(ctx, initCid, declId)
		table.insert(shape.methodNames, initCid)
	end
	local classConst = bc:addClassShape(shape)
	D.checkConstantNode(ctx, classConst, declId)
	bc:patchAux(auxOff, classConst)
	ctx.regTop = oldTop
end

local function compileClassDeclaration(ctx: Ctx, declId: number)
	assert(ctx.flagDebugClasses, "classes flag must be enabled")
	local decl = ctx.nodes[declId]
	local mod = decl.declModifier
	if mod == "None" then
		local reg = D.getExprLocalReg(ctx, decl.exprName)
		if reg >= 0 and (decl.super == 0 or reg ~= D.getExprLocalReg(ctx, decl.super)) then
			compileClassObject(ctx, declId, reg)
			return
		end
		local oldTop, tmp = ctx.regTop, D.allocReg(ctx, declId, 1)
		compileClassObject(ctx, declId, tmp)
		local lk, lr, la, lkey, lst, lfi = CompilerExpr.compileLValueUnboxed(ctx, decl.exprName)
		CompilerExpr.compileLValueUseUnboxed(ctx, lk, lr, la, lkey, lst, lfi, tmp, true, decl.exprName)
		ctx.regTop = oldTop
	elseif mod == "Export" or mod == "Local" or mod == "Const" then
		if mod == "Export" and not ctx.flagExportValue then
			D.raiseCompileError(ctx, decl.start, decl.finish, "export class requires LuauExportValueSyntax")
		end
		local reg = D.allocReg(ctx, declId, 1)
		D.pushLocal(ctx, decl.localName, reg, kDefaultAllocPc)
		if mod == "Export" then
			D.checkExportedLocal(ctx, decl.localName, decl.start, decl.finish)
			D.ensureExportTable(ctx, declId)
			ctx.exports.exportedClasses[decl.localName] = reg
		end
		compileClassObject(ctx, declId, reg)
	else
		error("Unexpected class declaration modifier: " .. tostring(mod))
	end
end

local function runClassVisitor(ctx: Ctx, rootId: number)
	local arena, nodes, kinds, lf, lc, lv =
		ctx.arena, ctx.nodes, ctx.kinds, ctx.listFirsts, ctx.listCounts, ctx.listValues
	local classStack: { number }, curCap = {}, false
	local function visit(nodeId: number)
		CompilerBuiltins.walkAst(arena, nodeId, function(id, k, n)
			if k == K.AstStatClass then
				if n.super ~= 0 then
					visit(n.super)
				end
				classStack[#classStack + 1] = id
				if #classStack > kMaxClassNest then
					D.raiseCompileError(
						ctx,
						n.start,
						n.finish,
						"Class nest exceeded the maximum depth of " .. kMaxClassNest
					)
				end
				local priv: { [number]: { offset: number, isStatic: boolean } } = {}
				local nI, nS, prevCap, anyCap = 0, 0, curCap, false
				if n.members ~= 0 then
					local f = lf[n.members]
					for i = f, f + lc[n.members] - 1 do
						local mid = lv[i]
						local mk, m = kinds[mid], nodes[mid]
						if mk == K.AstClassProperty and m.access == "Private" then
							priv[m.name], nI = { offset = nI, isStatic = false }, nI + 1
						elseif mk == K.AstClassMethod then
							if m.access == "Private" then
								priv[m.functionName], nS = { offset = nS, isStatic = true }, nS + 1
							end
							curCap = false
							visit(m["function"])
							anyCap = anyCap or curCap
						end
					end
				end
				if next(priv) ~= nil then
					ctx.classPrivateFieldOffsets[id] = priv
				end
				classStack[#classStack] = nil
				curCap = #classStack > 0 and (prevCap or anyCap)
				return false
			elseif k == K.AstExprFunction then
				local prev = curCap
				curCap = false
				visit(n.body)
				if curCap then
					assert(#classStack > 0, "expected enclosing classes")
					ctx.enclosingClasses[id] = table.clone(classStack)
				end
				curCap = prev or curCap
				return false
			elseif k == K.AstExprIndexName and n.privateAccess then
				curCap = true
			end
			return nil
		end)
	end
	visit(rootId)
end

return table.freeze({
	bind = bind,
	getClassNodeName = getClassNodeName,
	computePrivateFieldInfo = computePrivateFieldInfo,
	compilePrivateFieldAccess = compilePrivateFieldAccess,
	compileClassDeclaration = compileClassDeclaration,
	runClassVisitor = runClassVisitor,
})
