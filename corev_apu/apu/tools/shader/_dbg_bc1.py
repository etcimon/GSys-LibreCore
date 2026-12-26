#!/usr/bin/env python3
# Reproduce the BC2 image block for the failing texel and decode by hand.
import os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
import bc_dec, img_fmts

# Rebuild the BC2 image (fmt48) the same way img_init does, then pull the
# 16-byte block containing texel (5,8) -> block (1,2).
desc = sv.DESC['tex_bc267']
# find binding0 spec
b0 = desc['bindings'][0]
print('binding0 spec:', b0)
# img_init signature: img_init(spec, seed). spec from img_bind dict.
# We need the raw spec dict; bindings store (st,bd,size,out,kind,idx,spec)?
# Let's introspect.
print('bindings[0] type/len:', type(b0), len(b0) if hasattr(b0,'__len__') else '')
for i,x in enumerate(b0):
    print('  [%d]'%i, x if not isinstance(x,dict) else x)
