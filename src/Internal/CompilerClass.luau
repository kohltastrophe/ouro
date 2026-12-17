--!strict
--!optimize 2
--!native
-- Luau 0.750 user-defined classes visitor and bytecode emitter (CompileSyntax flat-vector edition).
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local BytecodeBuilder = require("./BytecodeBuilder")
local BytecodeDefs = require("./BytecodeDefs")
local CompilerBuiltins = require("./CompilerBuiltins")
local CompilerExpr = require("./CompilerExpr")

local OP = BytecodeDefs.Opcodes
const ExprLocal = 6
const ExprGlobal = 7
const ExprIndexName = 12
const ExprFunction = 14
const StatClass = 63
const ExprError = 78

const kInvalidReg = 255
const kDefaultAllocPc = 0xffffffff
const kMaxClassNest = 256
const CONST_LIM = "Exceeded constant limit; simplify the code to compile"
type Ctx = CompilerExpr.CompilerCtx
local D: any = nil
local function bind(deps: any)
	D = deps
end

local function getClassNodeName(ctx: Ctx, decl: any): string
	if decl.declModifier ~= 0 then
		return ctx.strings[ctx.localName[decl.localName]]
	end
	local ed = ctx.nodes[decl.exprName]
	local k = ed.x
	if k == ExprLocal then
		return ctx.strings[ctx.localName[ed.y]]
	elseif k == ExprGlobal then
		return ctx.strings[ed.y]
	elseif k == ExprError then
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

local function compilePrivateFieldAccess(ctx: Ctx, exprId: number, target: number, source: number, nc: boolean?)
	local d = ctx.nodes[exprId]
	local loc = ctx.locs[exprId]
	local off, nest, isStat = computePrivateFieldInfo(ctx, d.z, loc.x, loc.y)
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
	local decl = ctx.classes[ctx.nodes[declId].y]
	local oldTop, bc, sreg = ctx.regTop, ctx.bytecode, kInvalidReg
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
	local isNone = decl.declModifier == 0
	local nLoc = if isNone then ctx.locs[decl.exprName] else ctx.localLoc[decl.localName]
	local nameCid = addStrOrErr(ctx, getClassNodeName(ctx, decl), nLoc.x, nLoc.y)
	local nPInst, nPStat, hasCtor, temp = 0, 0, false, D.allocReg(ctx, declId, 1)
	local shape: BytecodeBuilder.ClassShape = {
		className = nameCid,
		numPrivateInstanceProps = 0,
		numPrivateStaticProps = 0,
		propertyNames = {},
		methodNames = {},
	}
	for _, m in decl.members do
		if not m.isMethod then
			if m.isPrivate then
				if nPInst >= 256 then
					D.raiseCompileError(ctx, m.startOff, m.endOff, "Exceeded private property limit")
				end
				nPInst += 1
			else
				table.insert(shape.propertyNames, addStrOrErr(ctx, ctx.strings[m.name], m.nameStart, m.nameEnd))
			end
		else
			CompilerExpr.compileExprFunction(ctx, m.func, temp, dest)
			local mname = ctx.strings[m.name]
			if m.isPrivate then
				if nPStat >= 256 then
					D.raiseCompileError(ctx, m.startOff, m.endOff, "Exceeded private method limit")
				end
				bc:emitABC(OP.LOP_NEWCLASSMEMBER, dest, 1, temp)
				bc:emitAux(nPStat)
				nPStat += 1
			else
				local cid = bc:addConstantString(mname)
				D.checkConstantNode(ctx, cid, m.func)
				table.insert(shape.methodNames, cid)
				bc:emitABC(OP.LOP_NEWCLASSMEMBER, dest, 0, temp)
				bc:emitAux(cid)
			end
			if mname == "__init" then
				if m.isPrivate then
					D.raiseCompileError(ctx, m.startOff, m.endOff, "private constructor is unsupported")
				end
				hasCtor = true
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
	local decl = ctx.classes[ctx.nodes[declId].y]
	local mod = decl.declModifier
	local loc = ctx.locs[declId]
	if mod == 0 then -- None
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
	elseif mod == 1 or mod == 2 or mod == 3 then -- Local, Const, Export
		if mod == 3 and not ctx.flagExportValue then
			D.raiseCompileError(ctx, loc.x, loc.y, "export class requires LuauExportValueSyntax")
		end
		local reg = D.allocReg(ctx, declId, 1)
		D.pushLocal(ctx, decl.localName, reg, kDefaultAllocPc)
		if mod == 3 then
			D.checkExportedLocal(ctx, decl.localName, loc.x, loc.y)
			D.ensureExportTable(ctx, declId)
			ctx.exports.exportedClasses[decl.localName] = reg
		end
		compileClassObject(ctx, declId, reg)
	else
		error("Unexpected class declaration modifier: " .. tostring(mod))
	end
end

local function runClassVisitor(ctx: Ctx, rootId: number)
	local tree = ctx.tree
	local nodes, locs, classes = tree.nodes, tree.locations, tree.classes
	local classStack: { number }, curCap = {}, false
	local function visit(nodeId: number)
		CompilerBuiltins.walkAst(tree, nodeId, function(id, k)
			if k == StatClass then
				local cls = classes[nodes[id].y]
				if cls.super ~= 0 then
					visit(cls.super)
				end
				classStack[#classStack + 1] = id
				if #classStack > kMaxClassNest then
					local loc = locs[id]
					D.raiseCompileError(ctx, loc.x, loc.y, "Class nest exceeded the maximum depth of " .. kMaxClassNest)
				end
				local priv: { [number]: { offset: number, isStatic: boolean } } = {}
				local nI, nS, prevCap, anyCap = 0, 0, curCap, false
				for _, m in cls.members do
					if not m.isMethod and m.isPrivate then
						priv[m.name], nI = { offset = nI, isStatic = false }, nI + 1
					elseif m.isMethod then
						if m.isPrivate then
							priv[m.name], nS = { offset = nS, isStatic = true }, nS + 1
						end
						curCap = false
						visit(m.func)
						anyCap = anyCap or curCap
					end
				end
				if next(priv) ~= nil then
					ctx.classPrivateFieldOffsets[id] = priv
				end
				classStack[#classStack] = nil
				curCap = #classStack > 0 and (prevCap or anyCap)
				return false
			elseif k == ExprFunction then
				local prev = curCap
				curCap = false
				visit(nodes[id].y)
				if curCap then
					assert(#classStack > 0, "expected enclosing classes")
					ctx.enclosingClasses[id] = table.clone(classStack)
				end
				curCap = prev or curCap
				return false
			elseif k == ExprIndexName and bit32.btest(nodes[id + 1].z, 1) then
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
